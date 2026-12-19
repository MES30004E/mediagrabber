import AVFoundation
import SwiftUI

struct PlaybackTracks {
    struct Group {
        let title: String
        let source: AVMediaSelectionGroup
        var options: [AVMediaSelectionOption] { source.options.filter(\.isPlayable) }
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

    var body: some View {
        HStack {
            ForEach(tracks.groups.indices, id: \.self) { index in
                let group = tracks.groups[index]
                let options = group.options
                Menu(group.title) {
                    Button("Automatic") {
                        if player.currentItem === item { item.selectMediaOptionAutomatically(in: group.source) }
                    }
                    if group.source.allowsEmptySelection {
                        Button("Off") {
                            if player.currentItem === item { item.select(nil as AVMediaSelectionOption?, in: group.source) }
                        }
                    }
                    ForEach(options.indices, id: \.self) { option in
                        Button("\(option + 1). \(options[option].displayName)") {
                            if player.currentItem === item { item.select(options[option], in: group.source) }
                        }
                    }
                }
            }
        }
    }
}
