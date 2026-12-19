import MorganBackendClient

enum DownloadReadiness {
    enum WorkerStatus: String {
        case notChecked = "not checked", responding, failed, cancelled
    }

    /// Deliberately accepts no arbitrary strings, paths, account state,
    /// selected route, stderr, URLs, or worker-supplied error messages.
    static func supportSummary(workerAvailable: Bool, transfersEnabled: Bool, status: WorkerStatus,
                               ffmpeg: Bool?, ffprobe: Bool?) -> String {
        func tool(_ present: Bool?) -> String {
            guard let present else { return "unknown" }
            return present ? "found" : "not found"
        }
        return [
            "MediaGrabber native readiness",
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
