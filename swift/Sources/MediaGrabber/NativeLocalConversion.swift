import Foundation
import MorganBackendClient

enum NativeLocalConversion {
    enum Failure: Error { case unsupportedWorker, failed }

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
        }

        func close() {
            lock.lock()
            defer { lock.unlock() }
            guard !closed else { return }
            closed = true
            try? input.fileHandleForWriting.close()
        }
    }

    static func convert(_ source: URL, in parent: URL, worker: WorkerConfiguration) async throws -> URL {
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
        var environment = worker.environment ?? [:]
        environment["MEDIAGRABBER_LOCAL_CONVERSION"] = "1"
        process.environment = environment
        process.currentDirectoryURL = worker.workingDirectory
        let owner = OwnerPipe()
        defer { owner.close() }
        process.standardInput = owner.input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { child in continuation.resume(returning: child.terminationStatus) }
                do { try owner.launch(process) } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            owner.close()
        }
        if status == 2 { throw CancellationError() }
        guard status == 0 else { throw Failure.failed }
        try destination.validateOutputs([output.path])
        return output
    }
}
