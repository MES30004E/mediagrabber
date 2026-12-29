import AppKit
import AVFoundation
import AVKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

enum LocalPlayback {
    enum Failure: Error, Equatable { case notLocal, unavailable, unsupported }
    enum ReferenceAvailability: Equatable, Sendable { case readable, unavailable, unverified }

    // File metadata calls can block on a slow mount even when AVFoundation
    // loads the asset itself asynchronously.
    static func inspectFile<Value: Sendable>(
        at url: URL, using read: @escaping @Sendable (URL) throws -> Value
    ) async throws -> Value {
        let check = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let scoped = url.isFileURL && url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let result = try read(url)
            try Task.checkCancellation()
            return result
        }
        return try await withTaskCancellationHandler {
            let result = try await check.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            check.cancel()
        }
    }

    static func referenceAvailability(at url: URL) async throws -> ReferenceAvailability {
        try await inspectFile(at: url) { url in
            do {
                try checkReadableFile(at: url)
                return .readable
            } catch {
                return isUnavailable(error) ? .unavailable : .unverified
            }
        }
    }

    static func playbackFileUnavailable(at url: URL, playerReportedUnavailable: Bool) async throws -> Bool {
        switch try await referenceAvailability(at: url) {
        case .unavailable: return true
        case .readable: return playerReportedUnavailable
        case .unverified: return false
        }
    }

    static func canRelinkReference(at url: URL) async throws -> Bool {
        try await referenceAvailability(at: url) == .unavailable
    }

    static func isUnavailable(_ error: Error) -> Bool {
        if (error as? Failure) == .unavailable { return true }
        guard let cocoa = error as? CocoaError else { return false }
        return [.fileNoSuchFile, .fileReadNoSuchFile, .fileReadNoPermission].contains(cocoa.code)
    }

    static func checkReadableFile(at url: URL) throws {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else {
            throw Failure.notLocal
        }
        let info = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isRegularFileKey, .isReadableKey])
        guard info.isRegularFile == true, info.isReadable == true else { throw Failure.unavailable }
    }

    static func contains(_ file: URL, on volume: URL) -> Bool {
        guard file.isFileURL, volume.isFileURL else { return false }
        let root = volume.standardizedFileURL.pathComponents
        let target = file.standardizedFileURL.pathComponents
        return !root.isEmpty && target.count > root.count && target.starts(with: root)
    }

    enum DriveEvent: Equatable { case unrelated, disconnected, reconnected }

    static func driveEvent(for file: URL, observedVolume: URL?, eventVolume: URL, mounted: Bool) -> DriveEvent {
        guard let observedVolume else {
            return contains(file, on: eventVolume) ? (mounted ? .reconnected : .disconnected) : .unrelated
        }
        guard observedVolume.standardizedFileURL == eventVolume.standardizedFileURL else { return .unrelated }
        return mounted ? .reconnected : .disconnected
    }

    static func durationLabel(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0, seconds < 1_000_000_000 else { return nil }
        let duration = Int(seconds.rounded(.down))
        let hours = duration / 3600
        let minutes = duration / 60 % 60
        let remainder = duration % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, remainder) }
        return String(format: "%d:%02d", minutes, remainder)
    }

    static func asset(at url: URL) async throws -> AVURLAsset {
        let prepared = try await prepare(at: url)
        return prepared.asset
    }

    static func prepare(at url: URL) async throws -> (asset: AVURLAsset, volume: URL?) {
        // A saved URL may cache resource attributes. Check the current path
        // while retaining the original URL for the security-scoped asset.
        let volume = try await inspectFile(at: url) { url -> URL? in
            try checkReadableFile(at: url)
            return try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeURLKey]).volume
        }
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable) else { throw Failure.unsupported }
        try Task.checkCancellation()
        return (asset, volume)
    }

    /// Exercise actual decode/seek state without sending audio to the host.
    /// Used by the isolated app smoke, not by ordinary playback.
    #if DEBUG
    @MainActor
    static func verifyMutedPlayback(_ asset: AVURLAsset, seekTarget: Double = 0.5) async throws {
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        defer {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        player.play()
        for _ in 0..<60 {
            if item.status == .failed { throw Failure.unsupported }
            let elapsed = player.currentTime().seconds
            if item.status == .readyToPlay && elapsed.isFinite && elapsed >= 0.05 {
                player.pause()
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard item.status == .readyToPlay, player.currentTime().seconds >= 0.05 else {
            throw Failure.unsupported
        }
        let target = CMTime(seconds: seekTarget, preferredTimescale: 600)
        let finished: Bool = await withCheckedContinuation { continuation in
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) {
                continuation.resume(returning: $0)
            }
        }
        try Task.checkCancellation()
        guard finished, abs(player.currentTime().seconds - target.seconds) < 0.1 else {
            throw Failure.unsupported
        }
    }
    #endif
}

struct LocalPlaybackWorkspace: View {
    @ObservedObject var library: LibraryStore
    var prepareConversion: ((URL) -> Void)? = nil
    var previewPlayback: URL? = nil
    @State private var query = ""
    @State private var filter = LocalMediaCatalog.Kind.all
    @State private var order = LocalMediaCatalog.Order.recent
    @State private var completedSearch: (SearchRequest, LocalMediaCatalog.SearchResult)?
    @State private var page = 0
    @State private var markedURLs: Set<URL> = []
    @State private var player = AVPlayer()
    @State private var selected: URL?
    @State private var mountedVolume: URL?
    @State private var status = "Choose a local audio or video file."
    @State private var work: Task<Void, Never>?
    @State private var playbackFailureCheck: Task<Void, Never>?
    @State private var readiness: NSKeyValueObservation?
    @State private var failed = false
    @State private var unavailable = false
    @State private var hasPlayerItem = false
    @State private var showingImporter = false
    @State private var importWork: Task<Void, Never>?
    @State private var scopedURL: URL?
    @State private var tracks: PlaybackTracks?
    @State private var mediaDuration: String?
    @State private var choosingReplacement = false
    @State private var replacementSource: ReplacementSource?
    @State private var confirmingReplacement = false
    @State private var replacement: Replacement?
    @State private var removingReference = false
    @State private var removalTarget: Set<URL>?
    @State private var removalWork: Task<Void, Never>?
    @State private var referenceRefresh = UUID()
    @State private var referenceCheck: (ReferenceRequest, LocalPlayback.ReferenceAvailability)?

    private struct Replacement {
        let source: ReplacementSource
        let candidate: URL
    }

    private enum ReplacementSource {
        case preview(URL), playback(URL)

        var url: URL {
            switch self {
            case .preview(let url), .playback(let url): return url
            }
        }
    }

    private struct SearchRequest: Equatable {
        let revision: UUID
        let query: String
        let filter: LocalMediaCatalog.Kind
        let order: LocalMediaCatalog.Order
    }

    private struct ReferenceRequest: Hashable {
        let url: URL
        let catalogRevision: UUID
        let refresh: UUID
    }

    private var marked: URL? {
        get { markedURLs.count == 1 ? markedURLs.first : nil }
        nonmutating set {
            if let newValue { markedURLs = [newValue] } else { markedURLs = [] }
        }
    }

    var body: some View {
        let catalog = library.catalog
        let request = SearchRequest(revision: catalog.revision, query: query, filter: filter, order: order)
        let currentSearch = completedSearch.flatMap { $0.0 == request ? $0.1 : nil }
        let visibleSelection = currentSearch?.visibleSelection(markedURLs, on: page) ?? []
        let markedEntry = marked.flatMap { id in
            currentSearch?.page(containing: id) == page ? currentSearch?.byID[id] : nil
        }
        let reference = !hasPlayerItem ? markedEntry.map {
            ReferenceRequest(url: $0.url, catalogRevision: catalog.revision, refresh: referenceRefresh)
        } : nil
        VStack(alignment: .leading, spacing: 12) {
            Text("Library").font(.title2.bold())
            HStack {
                Button("Add Media…") { showingImporter = true }
                    .disabled(library.saving)
                Button("Open Selected") { if let markedEntry { open(markedEntry.url) } }
                    .disabled(markedEntry == nil)
                Menu("Library Actions") {
                    if let prepareConversion {
                        Button("Convert Selected Video…") {
                            if let markedEntry, markedEntry.kind == .video { prepareConversion(markedEntry.url) }
                        }
                        .disabled(markedEntry?.kind != .video)
                    }
                    Button("Remove Selected from Library…") {
                        guard !visibleSelection.isEmpty else { return }
                        removalTarget = visibleSelection
                        removingReference = true
                    }
                    .disabled(visibleSelection.isEmpty || library.saving || removalWork != nil)
                }
                .fixedSize()
                .confirmationDialog("Remove selected Library entries?", isPresented: $removingReference,
                                    titleVisibility: .visible, presenting: removalTarget) { target in
                    Button("Remove from Library", role: .destructive) {
                        removeReferences(target)
                    }
                    Button("Cancel", role: .cancel) { removalTarget = nil }
                } message: { target in
                    Text("Remove \(target.count) selected references on this page? Media files and download History will stay unchanged.")
                }
                if let selected {
                    if !unavailable {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([selected])
                        }
                    }
                    Button("Close Media", action: clear)
                }
            }
            if let message = library.message {
                Text(message)
            }
            if library.saving { ProgressView("Saving Library…") }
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
                if let currentSearch {
                    if currentSearch.entries.isEmpty {
                        Text("No media matches the current search and filter.")
                            .foregroundColor(.secondary)
                    } else {
                        if currentSearch.pageCount > 1 {
                            HStack {
                                Button("Previous Page") { page -= 1; marked = nil }.disabled(page == 0)
                                Text("Page \(page + 1) of \(currentSearch.pageCount) · \(currentSearch.entries.count) results")
                                    .foregroundColor(.secondary)
                                Button("Next Page") { page += 1; marked = nil }.disabled(page + 1 >= currentSearch.pageCount)
                            }
                        }
                        Table(currentSearch.page(page), selection: $markedURLs) {
                            TableColumn("Name", value: \.title)
                            TableColumn("Type") { Text($0.kind.rawValue) }
                        }
                        .frame(minHeight: 110, maxHeight: hasPlayerItem ? 150 : .infinity)
                    }
                } else {
                    ProgressView("Updating Library…")
                        .frame(minHeight: 110)
                }
                if let entry = markedEntry, let reference {
                    let availability = referenceCheck.flatMap { $0.0 == reference ? $0.1 : nil }
                    HStack(spacing: 12) {
                        if availability == .readable { LibraryThumbnail(url: entry.url).id(reference) }
                        VStack(alignment: .leading) {
                            Text(entry.title).lineLimit(2)
                            Text(referenceStatus(availability)).font(.callout).foregroundColor(.secondary)
                                .accessibilityIdentifier("library-file-availability")
                        }
                        if availability == .unavailable || availability == .unverified {
                            Button("Check File Again") { referenceRefresh = UUID() }
                        }
                        if availability == .unavailable && !(unavailable && selected == entry.url) {
                            Button("Locate File…") { chooseReplacement(for: .preview(entry.url)) }
                                .disabled(work != nil || library.saving)
                        }
                    }
                }
            }
            if let selected {
                HStack(alignment: .firstTextBaseline) {
                    Text(selected.lastPathComponent).font(.headline).lineLimit(2)
                    Spacer()
                    if let mediaDuration {
                        Text(mediaDuration).monospacedDigit().foregroundColor(.secondary)
                            .accessibilityLabel("Duration \(mediaDuration)")
                    }
                }
            }
            if work != nil || playbackFailureCheck != nil {
                ProgressView("Checking media…")
            }
            if !status.isEmpty {
                Text(status).foregroundColor(failed ? .primary : .secondary)
            }
            if failed, let selected {
                if unavailable {
                    HStack {
                        Button("Check Again") { open(selected) }
                        Button("Locate File…") { chooseReplacement(for: .playback(selected)) }
                            .disabled(library.saving)
                    }
                    .disabled(work != nil)
                } else {
                    HStack {
                        Button("Open in Default Player…") { NSWorkspace.shared.open(selected) }
                        if let prepareConversion, LocalMediaCatalog.kind(of: selected) == .video {
                            Button("Convert This Video…") { prepareConversion(selected) }
                        }
                    }
                }
            }
            if hasPlayerItem && !failed && playbackFailureCheck == nil {
                if let tracks, let item = player.currentItem {
                    PlaybackTrackMenus(tracks: tracks, player: player, item: item)
                        .id(ObjectIdentifier(item))
                }
                NativePlayerView(player: player)
                    .frame(minHeight: 220)
            } else {
                Spacer()
            }
        }
        .task(id: reference) { @MainActor in
            guard let reference else { referenceCheck = nil; return }
            do {
                let availability = try await LocalPlayback.referenceAvailability(at: reference.url)
                try Task.checkCancellation()
                referenceCheck = (reference, availability)
            } catch { /* A newer selection or navigation owns the display. */ }
        }
        .task(id: request) { @MainActor in
            do {
                if !request.query.isEmpty {
                    try await Task.sleep(nanoseconds: 120_000_000)
                }
                let result = try await catalog.search(request.query, kind: request.filter, order: request.order)
                try Task.checkCancellation()
                let previous = completedSearch?.0
                let sameSearch = previous?.query == request.query && previous?.filter == request.filter &&
                    previous?.order == request.order
                let fallbackPage = sameSearch ? min(page, max(0, result.pageCount - 1)) : 0
                page = marked.flatMap { result.page(containing: $0) } ?? fallbackPage
                markedURLs = result.visibleSelection(markedURLs, on: page)
                completedSearch = (request, result)
            } catch {
                // A newer query, catalog update, or navigation canceled this search.
            }
        }
        .padding(16)
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: LocalMediaCatalog.mediaPickerTypes,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard importWork == nil else { return }
                importWork = Task { @MainActor in
                    defer { importWork = nil }
                    guard let imported = await library.importSelected(urls), !Task.isCancelled else { return }
                    if urls.count == 1, let url = imported.accepted.first {
                        marked = url
                        open(url)
                    } else if !urls.isEmpty {
                        status = "Library import: \(imported.added) added, \(imported.alreadyListed) already listed, \(imported.unsupported) not added."
                    }
                }
            case .failure:
                status = "The selected media couldn’t be imported."
            }
        }
        .background {
            // Separate import presenters keep Add and Locate callbacks distinct.
            Color.clear.fileImporter(isPresented: $choosingReplacement,
                                     allowedContentTypes: LocalMediaCatalog.mediaPickerTypes) { result in
                if receiveReplacement(result) { confirmingReplacement = true }
            }
        }
        .confirmationDialog("Use a new location for this Library entry?", isPresented: $confirmingReplacement,
                            presenting: replacement) { target in
            Button("Update Library Location") { confirmReplacement(target) }
            Button("Cancel", role: .cancel) { replacement = nil }
        } message: { target in
            Text("Replace the Library reference for \(target.source.url.lastPathComponent) with \(target.candidate.lastPathComponent)? MediaGrabber checks playability, not file identity. No media files will be moved or copied.")
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)
            .receive(on: RunLoop.main)) { note in
            guard let volume = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            if let marked, LocalPlayback.contains(marked, on: volume) { referenceRefresh = UUID() }
            guard let selection = selected,
                  LocalPlayback.driveEvent(for: selection, observedVolume: mountedVolume,
                                           eventVolume: volume, mounted: false) == .disconnected else { return }
            showFailure(unavailable: true)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
            .receive(on: RunLoop.main)) { note in
            guard let volume = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            if let marked, LocalPlayback.contains(marked, on: volume) { referenceRefresh = UUID() }
            guard unavailable, let selection = selected,
                  LocalPlayback.driveEvent(for: selection, observedVolume: mountedVolume,
                                           eventVolume: volume, mounted: true) == .reconnected else { return }
            status = "Storage appeared at this location. Choose Check Again to verify the file before playing."
        }
        .onAppear {
            #if DEBUG
            // Only the isolated hosted smoke supplies a preview URL. Use the
            // same open path and embedded player view as an ordinary selection.
            if let previewPlayback {
                marked = previewPlayback
                open(previewPlayback)
            }
            #endif
        }
        #if DEBUG
        .task { await verifyMountedRelinkIfRequested() }
        #endif
        .onDisappear {
            importWork?.cancel()
            removalWork?.cancel()
            clear()
        }
    }

    private func referenceStatus(_ availability: LocalPlayback.ReferenceAvailability?) -> String {
        switch availability {
        case nil: return "Checking file…"
        case .readable: return "File is readable. Playback has not been checked."
        case .unavailable: return "File unavailable. Reconnect its drive or locate the file."
        case .unverified: return "Couldn’t verify access to this file."
        }
    }

    private func open(_ url: URL) {
        clear()
        selected = url
        if url.startAccessingSecurityScopedResource() { scopedURL = url }
        status = ""
        work = Task { @MainActor in
            do {
                let (asset, volume) = try await LocalPlayback.prepare(at: url)
                try Task.checkCancellation()
                mountedVolume = volume
                let item = AVPlayerItem(asset: asset)
                player.replaceCurrentItem(with: item)
                hasPlayerItem = true
                readiness = item.observe(\.status, options: [.initial, .new]) { observed, _ in
                    Task { @MainActor in
                        guard player.currentItem === observed, playbackFailureCheck == nil else { return }
                        switch observed.status {
                        case .readyToPlay: status = ""
                        case .failed:
                            checkPlaybackFailure(for: observed, at: url)
                        default: status = "Preparing playback…"
                        }
                    }
                }
                let discovered = await PlaybackTracks.load(for: asset)
                if !Task.isCancelled && player.currentItem === item { tracks = discovered }
                let duration = try? await asset.load(.duration)
                if !Task.isCancelled && player.currentItem === item {
                    mediaDuration = duration.flatMap { LocalPlayback.durationLabel($0.seconds) }
                    #if DEBUG
                    if previewPlayback == url {
                        let proven = NativeWindowSmoke.recordLibraryPlayer(tracks: discovered, item: item, url: url)
                        if !proven { showFailure(unavailable: false) }
                    }
                    #endif
                }
            } catch {
                if Task.isCancelled { return }
                showFailure(unavailable: LocalPlayback.isUnavailable(error))
            }
            if !Task.isCancelled { work = nil }
        }
    }

    private func chooseReplacement(for source: ReplacementSource, presentPicker: Bool = true) {
        guard canReplace(source), work == nil, !library.saving else { return }
        replacementSource = source
        choosingReplacement = presentPicker
    }

    private func receiveReplacement(_ result: Result<URL, Error>) -> Bool {
        let source = replacementSource
        replacementSource = nil
        guard let source, canReplace(source), case .success(let candidate) = result else { return false }
        replacement = Replacement(source: source, candidate: candidate)
        return true
    }

    private func confirmReplacement(_ target: Replacement) {
        guard work == nil, canReplace(target.source) else { return }
        validateReplacement(target)
    }

    #if DEBUG
    @MainActor
    private func verifyMountedRelinkIfRequested() async {
        guard let fixture = NativeWindowSmoke.libraryRelinkFixture, previewPlayback == nil else { return }
        let source = ReplacementSource.preview(fixture.missing)
        marked = fixture.missing
        for _ in 0..<80 {
            if canReplace(source) { break }
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
        }
        guard !Task.isCancelled, canReplace(source) else { return }
        // Supply only the fixture picker result; exercise the same handlers,
        // selection check and async file validation as Locate File.
        chooseReplacement(for: source, presentPicker: false)
        guard receiveReplacement(.success(fixture.replacement)), let target = replacement else { return }
        confirmReplacement(target)
        await work?.value
        guard !Task.isCancelled, marked == fixture.replacement, !hasPlayerItem, selected == nil,
              status == "Library location updated." else { return }
        NativeWindowSmoke.recordLibraryRelink(fixture.replacement)
    }
    #endif

    private func canReplace(_ source: ReplacementSource) -> Bool {
        switch source {
        case .preview(let url):
            guard marked == url, !hasPlayerItem, let (request, availability) = referenceCheck else { return false }
            let search = SearchRequest(revision: library.catalog.revision, query: query, filter: filter, order: order)
            return completedSearch?.0 == search && completedSearch?.1.page(containing: url) == page &&
                request.url == url && request.catalogRevision == search.revision && request.refresh == referenceRefresh &&
                availability == .unavailable
        case .playback(let url): return selected == url && unavailable
        }
    }

    private func validateReplacement(_ target: Replacement) {
        replacement = nil
        let candidate = target.candidate
        work = Task { @MainActor in
            defer { if !Task.isCancelled { work = nil } }
            let scoped = candidate.startAccessingSecurityScopedResource()
            defer { if scoped { candidate.stopAccessingSecurityScopedResource() } }
            do {
                _ = try await LocalPlayback.asset(at: candidate)
                let originalUnavailable = try await LocalPlayback.canRelinkReference(at: target.source.url)
                try Task.checkCancellation()
                guard canReplace(target.source) else { return }
                guard originalUnavailable else {
                    referenceRefresh = UUID()
                    status = "The original location no longer appears unavailable. The Library entry is unchanged."
                    return
                }
                let replaced = await library.replaceReference(target.source.url, with: candidate)
                guard !Task.isCancelled, replaced else { return }
                // The save may finish after the user selects another entry.
                // Publish it to the catalog without taking over that selection.
                switch target.source {
                case .preview(let original) where marked == original:
                    marked = candidate
                    if selected == nil || selected == original {
                        clear()
                        status = "Library location updated."
                    }
                case .playback(let original) where selected == original:
                    if marked == original { marked = candidate }
                    open(candidate)
                default: break
                }
            } catch {
                if Task.isCancelled { return }
                status = "The selected file couldn’t be played. The Library entry is unchanged."
            }
        }
    }

    @MainActor
    private func removeReferences(_ targets: Set<URL>) {
        guard removalWork == nil, removalTarget == targets, !targets.isEmpty else { return }
        removalTarget = nil
        removalWork = Task { @MainActor in
            defer { removalWork = nil }
            guard let removed = await library.removeReferences(targets), !Task.isCancelled else { return }
            if let selected, removed.contains(selected) { clear() }
            markedURLs.subtract(removed)
            let skipped = targets.count - removed.count
            status = skipped == 0 ? "Removed \(removed.count) Library references. Media files were kept." :
                "Removed \(removed.count) Library references. \(skipped) were no longer listed. Media files were kept."
        }
    }

    private func checkPlaybackFailure(for item: AVPlayerItem, at url: URL) {
        work?.cancel()
        work = nil
        readiness = nil
        item.cancelPendingSeeks()
        player.pause()
        status = ""
        let playerReportedUnavailable = item.error.map(LocalPlayback.isUnavailable) ?? false
        playbackFailureCheck = Task { @MainActor in
            let unavailable = try? await LocalPlayback.playbackFileUnavailable(
                at: url, playerReportedUnavailable: playerReportedUnavailable
            )
            guard !Task.isCancelled, player.currentItem === item else { return }
            playbackFailureCheck = nil
            showFailure(unavailable: unavailable ?? playerReportedUnavailable)
        }
    }

    private func showFailure(unavailable: Bool = false) {
        work?.cancel()
        work = nil
        playbackFailureCheck?.cancel()
        playbackFailureCheck = nil
        readiness = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        hasPlayerItem = false
        tracks = nil
        mediaDuration = nil
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        failed = true
        self.unavailable = unavailable
        status = unavailable ? "This file is unavailable. Reconnect its drive or locate the file." :
            "This file couldn’t be played here. It may use an unsupported format."
    }

    private func clear() {
        work?.cancel()
        work = nil
        playbackFailureCheck?.cancel()
        playbackFailureCheck = nil
        readiness = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        tracks = nil
        mediaDuration = nil
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        hasPlayerItem = false
        selected = nil
        mountedVolume = nil
        failed = false
        unavailable = false
        replacement = nil
        replacementSource = nil
        choosingReplacement = false
        confirmingReplacement = false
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
