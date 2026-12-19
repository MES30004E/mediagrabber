import Foundation
import MorganBackendClient

/// Captured at confirmation. Default choices leave the worker's established
/// download settings unchanged, rather than supplying a second set of defaults.
struct TransferPreferences: Equatable, Sendable {
    enum Quality: String, CaseIterable, Sendable { case best = "Best", hd = "1080p", compact = "720p", small = "480p" }
    enum Output: String, CaseIterable, Sendable {
        case automatic = "Automatic", mp4 = "MP4", mkv = "MKV", m4a = "M4A audio", mp3 = "MP3 audio"
    }

    var quality = Quality.best
    var output = Output.automatic

    var summary: String {
        switch output {
        case .m4a, .mp3: return output.rawValue
        default: return "\(output.rawValue) · \(quality.rawValue)"
        }
    }

    var isAudio: Bool { output == .m4a || output == .mp3 }

    func options(downloadDir: String) -> DownloadOptions {
        var options = DownloadOptions(downloadDir: downloadDir)
        if !isAudio, quality != .best { options.quality = quality.rawValue }
        switch output {
        case .mp4: options.container = "MP4"
        case .mkv:
            options.container = "MKV"
            options.compatibility = "Original / Best Available"
        case .m4a: options.audioFormat = "M4A"
        case .mp3: options.audioFormat = "MP3"
        case .automatic: break
        }
        return options
    }
}
