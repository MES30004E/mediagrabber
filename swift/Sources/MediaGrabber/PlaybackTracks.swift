import AVFoundation
import Combine
import SwiftUI

struct PlaybackTracks {
    struct Group {
        enum Selection: Equatable {
            case track(Int), off, unknown
        }

        let title: String
        let source: AVMediaSelectionGroup
        var options: [AVMediaSelectionOption] { source.options.filter(\.isPlayable) }

        func selection(in item: AVPlayerItem) -> Selection {
            guard let selected = item.currentMediaSelection.selectedMediaOption(in: source) else {
                return source.allowsEmptySelection ? .off : .unknown
            }
            return options.firstIndex(of: selected).map(Selection.track) ?? .unknown
        }

        func label(for selection: Selection) -> String {
            switch selection {
            case .track(let index) where options.indices.contains(index): return options[index].displayName
            case .off: return "Off"
            default: return "Not selected"
            }
        }
    }

    let groups: [Group]

    static func load(for asset: AVAsset) async -> PlaybackTracks {
        var groups: [Group] = []
        for (title, characteristic) in [("Audio", AVMediaCharacteristic.audible), ("Subtitles", .legible)] {
            if Task.isCancelled { break }
            if let source = try? await asset.loadMediaSelectionGroup(for: characteristic) {
                let group = Group(title: title, source: source)
                if !group.options.isEmpty { groups.append(group) }
            }
        }
        return PlaybackTracks(groups: groups)
    }
}

struct PlaybackTrackMenus: View {
    let tracks: PlaybackTracks
    let player: AVPlayer
    let item: AVPlayerItem
    @State private var selections: [PlaybackTracks.Group.Selection] = []

    var body: some View {
        HStack {
            ForEach(tracks.groups.indices, id: \.self) { index in
                let group = tracks.groups[index]
                let options = group.options
                let selection = selections.indices.contains(index) ? selections[index] : group.selection(in: item)
                Menu {
                    Button("Automatic") {
                        if player.currentItem === item { item.selectMediaOptionAutomatically(in: group.source) }
                    }
                    if group.source.allowsEmptySelection {
                        Button {
                            if player.currentItem === item { item.select(nil as AVMediaSelectionOption?, in: group.source) }
                        } label: {
                            optionLabel("Off", selected: selection == .off)
                        }
                    }
                    ForEach(options.indices, id: \.self) { option in
                        Button {
                            if player.currentItem === item { item.select(options[option], in: group.source) }
                        } label: {
                            optionLabel("\(option + 1). \(options[option].displayName)", selected: selection == .track(option))
                        }
                    }
                } label: {
                    Text("\(group.title): \(group.label(for: selection))").lineLimit(1)
                }
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.mediaSelectionDidChangeNotification, object: item)
            .receive(on: RunLoop.main)) { _ in refresh() }
    }

    private func refresh() {
        guard player.currentItem === item else { return }
        selections = tracks.groups.map { $0.selection(in: item) }
    }

    @ViewBuilder private func optionLabel(_ title: String, selected: Bool) -> some View {
        if selected { Label(title, systemImage: "checkmark").accessibilityAddTraits(.isSelected) }
        else { Text(title) }
    }
}
