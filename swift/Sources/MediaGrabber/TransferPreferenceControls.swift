import SwiftUI

struct TransferPreferenceControls: View {
    @Binding var preferences: TransferPreferences
    var reviewedDetails: ReviewedMediaDetails? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Output", selection: $preferences.output) {
                    ForEach(TransferPreferences.Output.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Quality", selection: $preferences.quality) {
                    ForEach(TransferPreferences.Quality.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .disabled(preferences.isAudio || preferences.videoFormatID != nil)
            }
            HStack {
                Picker("Subtitles", selection: $preferences.subtitles) {
                    ForEach(TransferPreferences.SubtitleMode.allCases.filter { !preferences.isAudio || $0 != .embed }, id: \.self) {
                        Text($0.rawValue).tag($0)
                    }
                }
                if preferences.subtitles != .off {
                    Picker("Source", selection: $preferences.subtitleSource) {
                        ForEach(TransferPreferences.SubtitleSource.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    TextField("Language code", text: $preferences.subtitleLanguage)
                        .accessibilityLabel("Subtitle language code")
                        .frame(width: 105)
                }
            }
            if preferences.subtitles != .off {
                Text(preferences.subtitlesAreValid ? "Availability is checked by the download worker." :
                    "Enter a language code such as en or zh-Hant. Audio outputs can use separate subtitle files only.")
                    .foregroundColor(.secondary)
            }
            if let reviewedDetails {
                reportedDetails(reviewedDetails)
            }
        }
        .onChange(of: preferences.output) { _ in
            if preferences.isAudio && preferences.subtitles == .embed { preferences.subtitles = .sidecar }
        }
    }

    private func reportedDetails(_ details: ReviewedMediaDetails) -> some View {
        let languages = details.languages(for: preferences.subtitleSource)
        return VStack(alignment: .leading, spacing: 4) {
            if let duration = details.durationLabel {
                Text("Reported duration: \(duration)").monospacedDigit()
            }
            if preferences.subtitles != .off {
                if languages.isEmpty {
                    Text("Analysis didn’t report language codes for this source. You can still enter a code to check at transfer time.")
                } else {
                    Menu("Reported Subtitle Languages") {
                        ForEach(Array(languages.prefix(20)), id: \.self) { code in
                            Button(code) {
                                var updated = preferences
                                if details.choose(code, preferences: &updated) { preferences = updated }
                            }
                        }
                    }
                    if languages.count > 20 {
                        Text("Showing the first 20 reported codes. You can also enter a code manually.")
                    }
                }
            }
        }
        .foregroundColor(.secondary)
    }
}
