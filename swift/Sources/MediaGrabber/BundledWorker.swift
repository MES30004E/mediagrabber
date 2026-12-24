import Foundation
import MorganBackendClient

enum BundledWorker {
    static func permitsReviewedDownloads(_ worker: WorkerConfiguration?, packaging: String?, enabled: Bool) -> Bool {
        guard enabled, packaging == "embedded-worker", let worker else { return false }
        return worker.arguments.isEmpty && worker.executable.lastPathComponent == "MediaGrabberWorker"
    }

    /// Local conversion has no download or authentication authority. Do not
    /// expose controls on source or analysis-only previews that lack media tools.
    static func conversionConfiguration(_ worker: WorkerConfiguration?, packaging: String?) -> WorkerConfiguration? {
        guard let worker, worker.arguments.isEmpty,
              packaging == "embedded-worker" || packaging == "adjacent-tools" else { return nil }
        return worker
    }

    static func configuration(auxiliaryDirectory: URL?, state: URL, sharedArchive: URL? = nil) -> WorkerConfiguration? {
        guard let auxiliaryDirectory, state.isFileURL, state.path.hasPrefix("/") else { return nil }
        let executable = auxiliaryDirectory.appendingPathComponent("MediaGrabberWorker")
        guard let info = try? executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        var environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "MORGAN_DATA_DIR": state.appendingPathComponent("data").path,
            "MORGAN_CACHE_DIR": state.appendingPathComponent("cache").path,
            "MORGAN_LOG_DIR": state.appendingPathComponent("logs").path
        ]
        if let sharedArchive { environment["MEDIAGRABBER_SHARED_ARCHIVE"] = sharedArchive.path }
        return WorkerConfiguration(executable: executable, arguments: [], workingDirectory: state,
                                   environment: environment, requestTimeout: 20, shutdownTimeout: 10)
    }
}
