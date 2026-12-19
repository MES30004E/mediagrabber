import Foundation
import MorganBackendClient

enum BundledWorker {
    static func configuration(auxiliaryDirectory: URL?, state: URL) -> WorkerConfiguration? {
        guard let auxiliaryDirectory, state.isFileURL, state.path.hasPrefix("/") else { return nil }
        let executable = auxiliaryDirectory.appendingPathComponent("MediaGrabberWorker")
        guard let info = try? executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return WorkerConfiguration(executable: executable, arguments: [],
                                   workingDirectory: state,
                                   environment: [
                                       "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                       "MORGAN_DATA_DIR": state.appendingPathComponent("data").path,
                                       "MORGAN_CACHE_DIR": state.appendingPathComponent("cache").path,
                                       "MORGAN_LOG_DIR": state.appendingPathComponent("logs").path
                                   ], requestTimeout: 20, shutdownTimeout: 10)
    }
}
