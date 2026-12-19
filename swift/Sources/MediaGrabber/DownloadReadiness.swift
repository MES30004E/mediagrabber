import Foundation
import MorganBackendClient

enum DownloadReadiness {
    enum WorkerStatus: String {
        case notChecked = "not checked", responding, failed, cancelled
    }

    static func buildIdentity(version: String?, revision: String?) -> String {
        let checkedVersion = version.flatMap {
            $0.utf8.count <= 20 && $0.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil ? $0 : nil
        } ?? "unknown"
        guard let revision, revision.utf8.count == 40,
              revision.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return checkedVersion }
        return "\(checkedVersion) (\(revision.prefix(12)))"
    }

    /// No paths, account state, selected route, stderr, URLs, or
    /// worker-supplied error messages; bundle metadata is validated above.
    static func supportSummary(workerAvailable: Bool, transfersEnabled: Bool, status: WorkerStatus,
                               ffmpeg: Bool?, ffprobe: Bool?, version: String? = nil, revision: String? = nil) -> String {
        func tool(_ present: Bool?) -> String {
            guard let present else { return "unknown" }
            return present ? "found" : "not found"
        }
        return [
            "MediaGrabber native readiness",
            "App version: \(buildIdentity(version: version, revision: revision))",
            "Protocol: \(ProtocolContract.version)",
            "Build: \(transfersEnabled ? "transfers enabled" : "analysis only")",
            "Media worker: \(workerAvailable ? status.rawValue : "unavailable")",
            "FFmpeg: \(tool(ffmpeg))",
            "FFprobe: \(tool(ffprobe))",
            "Codec operation and online access: not tested",
        ].joined(separator: "\n")
    }

    static func scope(workerAvailable: Bool, transfersEnabled: Bool) -> String {
        guard workerAvailable else {
            return "The media worker is missing or unavailable. Local Library playback is still available."
        }
        guard transfersEnabled else {
            return "This build can analyse links, but downloads are disabled."
        }
        return "Downloads are enabled. This check does not contact a site or read browser cookies."
    }

    static func workerResult(_ capabilities: Capabilities) -> String {
        guard let tools = capabilities.mediaToolsPresent else {
            return "Media worker responds. This worker does not report whether media tools are available."
        }
        let missing = [("ffmpeg", "FFmpeg"), ("ffprobe", "FFprobe")].compactMap {
            tools[$0.0] == true ? nil : $0.1
        }
        guard missing.isEmpty else {
            return "Media worker responds. Missing: \(missing.joined(separator: ", ")). Conversion and subtitle embedding may be unavailable."
        }
        return "Media worker responds. FFmpeg and FFprobe were found. Codecs and online access were not tested."
    }
}
