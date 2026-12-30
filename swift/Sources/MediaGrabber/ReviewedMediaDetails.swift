import Foundation
import MorganBackendClient

/// Reported metadata from the completed analysis or an explicit inspection.
struct ReviewedMediaDetails {
    let durationLabel: String?
    private let normal: Set<String>
    private let captions: Set<String>

    init(_ item: MediaItem) {
        self.init(seconds: item.durationSeconds, normal: item.availableSubtitles, captions: item.automaticCaptions)
    }

    init(_ item: InspectedMedia) {
        self.init(seconds: item.durationSeconds, normal: item.availableSubtitles, captions: item.automaticCaptions)
    }

    private init(seconds: Double?, normal: [String], captions: [String]) {
        durationLabel = Self.durationLabel(for: seconds)
        self.normal = Set(normal.prefix(100).filter(TransferPreferences.isSubtitleLanguage))
        self.captions = Set(captions.prefix(100).filter(TransferPreferences.isSubtitleLanguage))
    }

    func languages(for source: TransferPreferences.SubtitleSource) -> [String] {
        switch source {
        case .manual: return normal.sorted()
        case .automatic: return captions.sorted()
        case .both: return normal.union(captions).sorted()
        }
    }

    @discardableResult
    func choose(_ language: String, preferences: inout TransferPreferences) -> Bool {
        guard preferences.subtitles != .off else { return false }
        switch preferences.subtitleSource {
        case .manual: guard normal.contains(language) else { return false }
        case .automatic: guard captions.contains(language) else { return false }
        case .both: guard normal.contains(language) || captions.contains(language) else { return false }
        }
        preferences.subtitleLanguage = language
        return true
    }

    private static func durationLabel(for seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, (1...Double(Int32.max)).contains(seconds) else { return nil }
        let total = Int(seconds)
        let hours = total / 3600, minutes = (total / 60) % 60, remainder = total % 60
        let paddedSeconds = String(format: "%02d", remainder)
        if hours == 0 { return "\(minutes):\(paddedSeconds)" }
        return "\(hours):\(String(format: "%02d", minutes)):\(paddedSeconds)"
    }
}

/// Treat duplicate IDs as ambiguous, even if only one matching row would
/// otherwise be eligible for the current output and audio options. A separate
/// stream is offered only when the item reports something to pair it with.
struct InspectedStreamChoices {
    let video: [InspectedMedia.Format]
    let audio: [InspectedMedia.Format]

    init(_ item: InspectedMedia, preferences: TransferPreferences) {
        let grouped = Dictionary(grouping: item.formats, by: \.id)
        let unique = item.formats.filter {
            $0.selectable == true && grouped[$0.id]?.count == 1 && TransferPreferences.isFormatID($0.id)
        }
        // A shortened list cannot show that a counterpart is missing. The worker
        // still checks the pairing against fresh formats before any transfer.
        let hasSeparateAudio = item.formatsTruncated || item.formats.contains { format in
            guard format.audio && !format.video else { return false }
            guard let language = preferences.audioLanguage else { return true }
            return format.language.caseInsensitiveCompare(language) == .orderedSame
        }
        let hasSeparateVideo = item.formatsTruncated || item.formats.contains { $0.videoOnly == true }
        if preferences.isAudio {
            video = []
        } else {
            video = unique.filter { format in
                guard format.video else { return false }
                if preferences.audioFormatID != nil { return format.videoOnly == true }
                if let language = preferences.audioLanguage {
                    return (format.videoOnly == true && hasSeparateAudio) ||
                        (format.audio && format.language.caseInsensitiveCompare(language) == .orderedSame)
                }
                return format.audio || (format.videoOnly == true && hasSeparateAudio)
            }
        }
        let selectedVideo = preferences.videoFormatID.flatMap { id in unique.first { $0.id == id } }
        let audioCanPair = preferences.isAudio || (hasSeparateVideo &&
            (selectedVideo == nil || selectedVideo?.videoOnly == true))
        audio = audioCanPair ? unique.filter { $0.audioOnly == true } : []
    }
}
