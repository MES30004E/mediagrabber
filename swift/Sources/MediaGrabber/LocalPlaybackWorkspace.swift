import AppKit
import AVFoundation
import AVKit
import SwiftUI
import UniformTypeIdentifiers

enum LocalPlayback {
    enum Failure: Error { case notLocal, unavailable, unsupported }

    static func asset(at url: URL) async throws -> AVURLAsset {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else {
            throw Failure.notLocal
        }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey])
        guard info.isRegularFile == true, info.isReadable == true else { throw Failure.unavailable }
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable) else { throw Failure.unsupported }
        try Task.checkCancellation()
        return asset
    }
}

struct LocalPlaybackWorkspace: View {
    @ObservedObject var library: LibraryStore
    @State private var query = ""
    @State private var filter = LocalMediaCatalog.Kind.all
    @State private var order = LocalMediaCatalog.Order.recent
    @State private var marked: URL?
    @State private var player = AVPlayer()
    @State private var selected: URL?
    @State private var status = "Choose a local audio or video file."
    @State private var work: Task<Void, Never>?
    @State private var readiness: NSKeyValueObservation?
    @State private var failed = false
    @State private var hasPlayerItem = false
    @State private var showingImporter = false
    @State private var scopedURL: URL?
    @State private var tracks: PlaybackTracks?

    var body: some View {
        let results = library.catalog.matching(query, kind: filter, order: order)
        VStack(alignment: .leading, spacing: 12) {
            Text("Library").font(.title2.bold())
            HStack {
                Button("Add Media…") { showingImporter = true }
                Button("Open Selected") { if let marked { open(marked) } }
                    .disabled(!results.contains { $0.id == marked })
                if let selected {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([selected])
                    }
                    Button("Close Media", action: clear)
                }
            }
            if let message = library.message {
                Text(message)
            }
            if !library.catalog.entries.isEmpty {
                HStack {
                    TextField("Search Library", text: $query)
                        .accessibilityLabel("Search Library")
                    Picker("Type", selection: $filter) {
                        ForEach(LocalMediaCatalog.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Sort", selection: $order) {
                        ForEach(LocalMediaCatalog.Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                if results.isEmpty {
                    Text("No media matches the current search and filter.")
                        .foregroundColor(.secondary)
                } else {
                    Table(results, selection: $marked) {
                        TableColumn("Name", value: \.title)
                        TableColumn("Type") { Text($0.kind.rawValue) }
                    }
                    .frame(minHeight: 110, maxHeight: hasPlayerItem ? 150 : .infinity)
                }
                if !hasPlayerItem, let entry = results.first(where: { $0.id == marked }) {
                    HStack(spacing: 12) {
                        LibraryThumbnail(url: entry.url).id(entry.id)
                        Text(entry.title).lineLimit(2)
                    }
                }
            }
            if let selected {
                Text(selected.lastPathComponent).font(.headline).lineLimit(2)
            }
            if work != nil {
                ProgressView("Checking media…")
            }
            if !status.isEmpty {
                Text(status).foregroundColor(failed ? .primary : .secondary)
            }
            if failed, let selected {
                Button("Open in Default Player…") { NSWorkspace.shared.open(selected) }
            }
            if hasPlayerItem && !failed {
                if let tracks, let item = player.currentItem {
                    PlaybackTrackMenus(tracks: tracks, player: player, item: item)
                }
                NativePlayerView(player: player)
                    .frame(minHeight: 220)
            } else {
                Spacer()
            }
        }
        .padding(16)
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.movie, .audio],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                let added = library.add(urls)
                if added.count == 1, let url = added.first {
                    marked = url
                    open(url)
                }
            case .failure:
                status = "The selected media couldn’t be imported."
            }
        }
        .onDisappear(perform: clear)
    }

    private func open(_ url: URL) {
        clear()
        selected = url
        if url.startAccessingSecurityScopedResource() { scopedURL = url }
        status = ""
        work = Task { @MainActor in
            do {
                let asset = try await LocalPlayback.asset(at: url)
                try Task.checkCancellation()
                let item = AVPlayerItem(asset: asset)
                player.replaceCurrentItem(with: item)
                hasPlayerItem = true
                readiness = item.observe(\.status, options: [.initial, .new]) { observed, _ in
                    Task { @MainActor in
                        guard player.currentItem === observed else { return }
                        switch observed.status {
                        case .readyToPlay: status = ""
                        case .failed: showFailure()
                        default: status = "Preparing playback…"
                        }
                    }
                }
                let discovered = await PlaybackTracks.load(for: asset)
                if !Task.isCancelled && player.currentItem === item { tracks = discovered }
            } catch {
                if Task.isCancelled { return }
                showFailure()
            }
            if !Task.isCancelled { work = nil }
        }
    }

    private func showFailure() {
        player.pause()
        failed = true
        status = "This file couldn’t be played here. It may be unavailable or use an unsupported format."
    }

    private func clear() {
        work?.cancel()
        work = nil
        readiness = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        tracks = nil
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        hasPlayerItem = false
        selected = nil
        failed = false
        status = "Choose a local audio or video file."
    }
}

private struct NativePlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player = nil
    }
}
