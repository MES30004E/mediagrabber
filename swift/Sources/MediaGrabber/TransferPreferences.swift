import Foundation
import MorganBackendClient

/// Captured at confirmation. Default choices leave the worker's established
/// download settings unchanged, rather than supplying a second set of defaults.
struct TransferPreferences: Codable, Equatable, Sendable {
    /// An editor grants authority only over its selected and visible rows in
    /// one completed review, even if other pages retain their selections.
    struct OverrideEdit: Equatable, Sendable {
        let request: UUID
        let targets: Set<UUID>

        init?(request: UUID?, selected: Set<UUID>, visible: Set<UUID>) {
            let targets = selected.intersection(visible)
            guard let request, !targets.isEmpty else { return nil }
            self.request = request
            self.targets = targets
        }

        func updated(_ existing: [UUID: TransferPreferences], using preferences: TransferPreferences?,
                     current: Self?) -> [UUID: TransferPreferences]? {
            guard current == self, preferences?.areValid != false,
                  preferences?.hasItemStreamOverride != true || targets.count == 1 else { return nil }
            var updated = existing
            for target in targets { updated[target] = preferences }
            return updated
        }
    }

    enum Quality: String, Codable, CaseIterable, Sendable { case best = "Best", hd = "1080p", compact = "720p", small = "480p" }
    enum Output: String, Codable, CaseIterable, Sendable {
        case automatic = "Automatic", mp4 = "MP4", mkv = "MKV", m4a = "M4A audio", mp3 = "MP3 audio"
    }
    enum SubtitleMode: String, Codable, CaseIterable, Sendable {
        case off = "Off", sidecar = "Separate file", embed = "Embed in video"
    }
    enum SubtitleSource: String, Codable, CaseIterable, Sendable {
        case manual = "Normal subtitles", both = "Normal + automatic captions", automatic = "Automatic captions only"
    }

    var quality = Quality.best
    var output = Output.automatic
    var subtitles = SubtitleMode.off
    var subtitleSource = SubtitleSource.manual
    var subtitleLanguage = "en"
    // Per-item, for this review only; never a saved batch default.
    var audioLanguage: String? = nil
    var videoFormatID: String? = nil
    var audioFormatID: String? = nil

    var summary: String {
        let base = isAudio || videoFormatID != nil ? output.rawValue : "\(output.rawValue) · \(quality.rawValue)"
        var format = base
        if let videoFormatID { format += " · Video stream: \(videoFormatID)" }
        if let audioFormatID { format += " · Audio stream: \(audioFormatID)" }
        if let audioLanguage { format += " · Required audio: \(audioLanguage)" }
        guard let language = requestedSubtitleLanguage else { return format }
        return "\(format) · \(subtitles.rawValue): \(language) (\(subtitleSource.rawValue))"
    }

    var isAudio: Bool { output == .m4a || output == .mp3 }

    static func isSubtitleLanguage(_ value: String) -> Bool {
        value.utf8.count <= 35 &&
            value.range(of: #"\A[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*\z"#, options: .regularExpression) != nil
    }

    var requestedSubtitleLanguage: String? {
        guard subtitles != .off, !(isAudio && subtitles == .embed),
              Self.isSubtitleLanguage(subtitleLanguage) else {
            return nil
        }
        return subtitleLanguage
    }

    var subtitlesAreValid: Bool { subtitles == .off || requestedSubtitleLanguage != nil }

    static func isAudioLanguage(_ code: String) -> Bool {
        code.utf8.count <= 64 && code.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_.@-]{0,63}\z"#,
                                              options: .regularExpression) != nil
    }

    static func isFormatID(_ id: String) -> Bool {
        id.utf8.count <= 128 && id.range(of: #"\A[A-Za-z0-9_.:-]{1,128}\z"#, options: .regularExpression) != nil
    }

    var hasItemStreamOverride: Bool { audioLanguage != nil || videoFormatID != nil || audioFormatID != nil }

    var areValid: Bool {
        subtitlesAreValid && (audioLanguage.map(Self.isAudioLanguage) ?? true) &&
            (videoFormatID.map(Self.isFormatID) ?? true) && (audioFormatID.map(Self.isFormatID) ?? true) &&
            !(isAudio && videoFormatID != nil) &&
            !(audioFormatID != nil && (audioLanguage != nil || audioFormatID == videoFormatID))
    }

    func requiresUnavailableMediaTools(_ tools: [String: Bool]?) -> Bool {
        // Older workers have no presence field. Leave their existing behavior
        // unchanged. The default format may use the engine's combined stream.
        guard let tools else { return false }
        let explicitlyProcesses = output != .automatic || subtitles == .embed
        return explicitlyProcesses && (tools["ffmpeg"] == false || tools["ffprobe"] == false)
    }

    // Do not retain arbitrary input (including accidental pasted URLs). Only
    // a supported language tag and the small enum values may reach storage.
    private var persistenceValue: TransferPreferences? {
        guard subtitlesAreValid else { return nil }
        var value = self
        value.audioLanguage = nil
        value.videoFormatID = nil
        value.audioFormatID = nil
        if value.subtitles == .off { value.subtitleLanguage = "en" }
        return value
    }

    static func restore(_ data: Data) -> TransferPreferences {
        guard data.count <= 1024, let saved = try? JSONDecoder().decode(Self.self, from: data),
              let clean = saved.persistenceValue else { return .init() }
        return clean
    }

    func savedData() -> Data? {
        guard let value = persistenceValue else { return nil }
        return try? JSONEncoder().encode(value)
    }

    func options(downloadDir: String) -> DownloadOptions {
        var options = DownloadOptions(downloadDir: downloadDir)
        if let audioLanguage, Self.isAudioLanguage(audioLanguage) { options.audioLanguage = audioLanguage }
        if let videoFormatID, Self.isFormatID(videoFormatID) { options.videoFormatID = videoFormatID }
        if let audioFormatID, Self.isFormatID(audioFormatID) { options.audioFormatID = audioFormatID }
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
        if let language = requestedSubtitleLanguage {
            options.subtitleLanguage = language
            options.subtitleSource = subtitleSource.rawValue
            options.writeSubtitles = subtitles == .sidecar
            options.embedSubtitles = subtitles == .embed
        }
        return options
    }
}
