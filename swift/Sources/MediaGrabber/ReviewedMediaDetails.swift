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
