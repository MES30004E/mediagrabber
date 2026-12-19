import SwiftUI

struct TransferPreferenceControls: View {
    @Binding var preferences: TransferPreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Output", selection: $preferences.output) {
                    ForEach(TransferPreferences.Output.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Quality", selection: $preferences.quality) {
                    ForEach(TransferPreferences.Quality.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .disabled(preferences.isAudio)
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
        }
        .onChange(of: preferences.output) { _ in
            if preferences.isAudio && preferences.subtitles == .embed { preferences.subtitles = .sidecar }
        }
    }
}
