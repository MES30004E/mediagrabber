import Foundation
import MorganBackendClient

enum DownloadReadiness {
    enum WorkerStatus: String {
        case notChecked = "not checked", responding, failed, cancelled
    }

    static func packageVersion(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 17,
              value.range(of: #"\A[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2}(?:\.[0-9]{6})?\z"#,
                          options: .regularExpression) != nil else { return nil }
        return value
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
                               ffmpeg: Bool?, ffprobe: Bool?, version: String? = nil, revision: String? = nil,
                               ytDlpPackageVersion: String? = nil) -> String {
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
            "yt-dlp package: \(packageVersion(ytDlpPackageVersion) ?? "not reported")",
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
        let package = packageVersion(capabilities.ytDlpPackageVersion) ?? "not reported"
        return "Media worker responds. yt-dlp package: \(package). \(mediaToolResult(capabilities.mediaToolsPresent)) Codecs and online access were not tested."
    }

    static func mediaToolResult(_ tools: [String: Bool]?) -> String {
        let names = [("ffmpeg", "FFmpeg"), ("ffprobe", "FFprobe")]
        let missing = names.compactMap { tools?[$0.0] == false ? $0.1 : nil }
        let unreported = names.compactMap { tools?[$0.0] == nil ? $0.1 : nil }
        if missing.isEmpty && unreported.isEmpty { return "FFmpeg and FFprobe were found." }
        var details: [String] = []
        if !missing.isEmpty { details.append("Not found: \(missing.joined(separator: ", ")).") }
        if !unreported.isEmpty { details.append("Not reported: \(unreported.joined(separator: ", ")).") }
        details.append("Conversion and subtitle embedding may be unavailable.")
        return details.joined(separator: " ")
    }
}
