import Darwin
import Foundation
import MorganBackendClient

enum NativeLocalConversion {
    enum Failure: Error { case unsupportedWorker, incompatiblePreset, failed }

    enum Resolution: String, CaseIterable, Identifiable, Sendable {
        case original, hd = "1080p", compact = "720p"
        var id: Self { self }
        var title: String { self == .original ? "Original size" : "Up to " + rawValue }
    }

    enum Preset: String, CaseIterable, Identifiable, Sendable {
        case quickTime = "quicktime"
        case smallFile = "small-file"
        case remux

        var id: Self { self }

        var title: String {
            switch self {
            case .quickTime: return "QuickTime Compatible"
            case .smallFile: return "Smaller File (HEVC)"
            case .remux: return "Copy Streams (Remux)"
            }
        }

        var detail: String {
            switch self {
            case .quickTime: return "Makes an H.264 MP4 for broad playback support."
            case .smallFile: return "Uses HEVC for better compression. Older devices may not play it."
            case .remux: return "Repackages MP4-compatible streams without re-encoding. Incompatible streams require another preset."
            }
        }
    }

    /// Serialize the cancellation handler and normal cleanup. Only the read
    /// end is inherited by the worker; closing the writer asks it to stop.
    private final class OwnerPipe: @unchecked Sendable {
        let input = Pipe()
        private let lock = NSLock()
        private var closed = false

        func launch(_ process: Process) throws {
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { throw CancellationError() }
            do { try process.run() } catch { throw Failure.failed }
            try? input.fileHandleForReading.close()
        }

        func close() {
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { return }
            closed = true
            try? input.fileHandleForWriting.close()
        }
    }

    static func convert(_ source: URL, in parent: URL, worker: WorkerConfiguration,
                        preset: Preset = .quickTime, resolution: Resolution = .original,
                        keepSubtitles: Bool = true, progress: AsyncStream<Int>.Continuation? = nil) async throws -> URL {
        defer { progress?.finish() }
        guard worker.arguments.isEmpty else { throw Failure.unsupportedWorker }
        try Task.checkCancellation()
        try LocalPlayback.checkReadableFile(at: source)
        let destination = try TransferDestination.reserve(in: parent)
        try destination.validateEmpty()
        let output = destination.directory.appendingPathComponent("Converted.mp4")
        let process = Process()
        process.executableURL = worker.executable
        process.arguments = ["--convert-local", source.path, destination.directory.path,
                             String(destination.workerDevice), String(destination.workerInode)]
        if resolution != .original || !keepSubtitles {
            process.arguments?.append(contentsOf: [preset.rawValue, resolution.rawValue, keepSubtitles ? "keep" : "strip"])
        } else if preset != .quickTime {
            process.arguments?.append(preset.rawValue)
        }
        var environment = worker.environment ?? [:]
        environment["MEDIAGRABBER_LOCAL_CONVERSION"] = "1"
        process.environment = environment
        process.currentDirectoryURL = worker.workingDirectory
        let owner = OwnerPipe()
        defer { owner.close() }
        process.standardInput = owner.input
        let updates = progress.map { _ in Pipe() }
        let drained = DispatchGroup()
        if let updates { process.standardOutput = updates }
        else { process.standardOutput = FileHandle.nullDevice }
        process.standardError = FileHandle.nullDevice
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if updates != nil { drained.enter() }
                process.terminationHandler = { child in continuation.resume(returning: child.terminationStatus) }
                do {
                    try owner.launch(process)
                    if let progress, let updates {
                        try? updates.fileHandleForWriting.close()
                        // Drain on a dedicated queue, not the cooperative executor.
                        DispatchQueue.global(qos: .utility).async {
                            let reader = updates.fileHandleForReading
                            defer { try? reader.close(); progress.finish(); drained.leave() }
                            var seen = 0
                            var buffer = [UInt8](repeating: 0, count: 256)
                            while true {
                                let count = buffer.withUnsafeMutableBytes {
                                    Darwin.read(reader.fileDescriptor, $0.baseAddress, $0.count)
                                }
                                if count < 0 && errno == EINTR { continue }
                                guard count > 0 else { break }
                                for value in buffer.prefix(count) where Int(value) > seen && value < 100 {
                                    seen = Int(value)
                                    progress.yield(seen)
                                }
                            }
                        }
                    }
                } catch {
                    if updates != nil { drained.leave() }
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            owner.close()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            drained.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
        if status == 2 { throw CancellationError() }
        if status == 3 { throw Failure.incompatiblePreset }
        guard status == 0 else { throw Failure.failed }
        try destination.validateOutputs([output.path])
        return output
    }
}
