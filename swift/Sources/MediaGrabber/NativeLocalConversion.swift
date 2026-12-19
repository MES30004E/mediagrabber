import Foundation
import MorganBackendClient

enum NativeLocalConversion {
    enum Failure: Error { case unsupportedWorker, failed }

    static func convert(_ source: URL, in parent: URL, worker: WorkerConfiguration) async throws -> URL {
        guard worker.arguments.isEmpty else { throw Failure.unsupportedWorker }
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
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let status = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
            process.terminationHandler = { child in continuation.resume(returning: child.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: Failure.failed) }
        }
        guard status == 0 else { throw Failure.failed }
        try destination.validateOutputs([output.path])
        return output
    }
}
