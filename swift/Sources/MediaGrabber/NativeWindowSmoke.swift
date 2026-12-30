#if DEBUG
import AppKit
import AVFoundation
import Darwin
import MorganBackendClient

/// Hosted debug-only verification of the actual application's own window.
/// Never captures the desktop or reads user state.
@MainActor
enum NativeWindowSmoke {
    enum Screen: String { case download, library, history, convert }
    private static var started = false
    private static var currentLibraryPreview: URL?
    private static var expectsTracks = false
    private static var libraryPlayerReady = false
    private static var libraryRelinkReady = false
    private(set) static var libraryRelinkFixture: (missing: URL, replacement: URL)?
    private static var downloadPage: (visible: Int, total: Int)?
    private static var conversionWorkspaceReady = false
    struct WorkspaceDownload {
        let input: String
        let parent: URL
        var count = 1
    }
    private static var workspaceDownload: WorkspaceDownload?
    private static var workspaceDownloadResult: DownloadCompleted?
    private static var workspaceDownloadFinished = false
    private(set) static var checkingBatchClear = false
    private(set) static var batchClearFinished = false
    private static var completedBatchRowsMounted = false
    private static var batchCapturesFinished = false
    private static var expectedHistoryAttempt: UUID?
    private static var historyAttemptMounted = false
    private static var historyRefreshReady = false
    private(set) static var historyRefreshFixture: HistoryRefreshFixture?
    static let downloadFixtureCount = 240

    struct HistoryRefreshFixture: Sendable {
        let selected: UUID
        let added: Set<UUID>
        let journalDirectory: URL
        let stagingDirectory: URL

        func setNewerRecordsVisible(_ visible: Bool) async throws {
            let move = Task.detached(priority: .utility) {
                let (source, target) = visible ? (stagingDirectory, journalDirectory) : (journalDirectory, stagingDirectory)
                for id in added {
                    try Task.checkCancellation()
                    let filename = id.uuidString + ".json"
                    try FileManager.default.moveItem(at: source.appendingPathComponent(filename),
                                                     to: target.appendingPathComponent(filename))
                }
            }
            try await withTaskCancellationHandler { try await move.value } onCancel: { move.cancel() }
        }
    }

    static var workspaceDownloadEnabled: Bool {
        guard fixtureDirectory() != nil, loopbackPort != nil else { return false }
        let packaging = Bundle.main.object(forInfoDictionaryKey: "MediaGrabberMediaPackaging") as? String
        let purpose = Bundle.main.object(forInfoDictionaryKey: "MediaGrabberBuildPurpose") as? String
        return packaging == "embedded-worker" && purpose == "development-preview"
    }

    private static var loopbackPort: UInt16? {
        guard let raw = ProcessInfo.processInfo.environment["MEDIAGRABBER_SMOKE_DOWNLOAD_PORT"],
              let port = UInt16(raw), port > 0, String(port) == raw else { return nil }
        return port
    }

    static func nextWorkspaceDownload() async -> WorkspaceDownload? {
        for _ in 0..<450 {
            if let request = workspaceDownload {
                workspaceDownload = nil
                return request
            }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return nil }
        }
        return nil
    }

    static func finishWorkspaceDownload(_ result: DownloadCompleted?) {
        guard workspaceDownloadEnabled, !workspaceDownloadFinished else { return }
        workspaceDownloadResult = result
        workspaceDownloadFinished = true
    }

    static func recordBatchClear() {
        if checkingBatchClear { batchClearFinished = true }
    }

    static func waitForBatchCaptures() async -> Bool {
        guard checkingBatchClear else { return false }
        completedBatchRowsMounted = true
        for _ in 0..<200 {
            guard !Task.isCancelled, checkingBatchClear else { return false }
            if batchCapturesFinished { return true }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return false }
        }
        return false
    }

    static func recordHistoryRow(_ record: TransferJournal.Record) {
        guard workspaceDownloadEnabled, let expectedHistoryAttempt, record.id == expectedHistoryAttempt,
              record.state == .completed else { return }
        historyAttemptMounted = true
    }

    static func recordHistoryRefresh() {
        if historyRefreshFixture != nil { historyRefreshReady = true }
    }

    static func recordDownloadPage(visibleCount: Int, totalCount: Int) {
        guard fixtureDirectory() != nil, visibleCount == PreviewRow.pageSize,
              totalCount == downloadFixtureCount else { return }
        downloadPage = (visibleCount, totalCount)
    }

    static func recordConversionWorkspace() {
        if fixtureDirectory() != nil { conversionWorkspaceReady = true }
    }

    static func recordLibraryRelink(_ url: URL) {
        if url == libraryRelinkFixture?.replacement { libraryRelinkReady = true }
    }

    static func recordLibraryPlayer(tracks: PlaybackTracks, item: AVPlayerItem, url: URL) -> Bool {
        guard started, url == currentLibraryPreview else { return false }
        guard item.status != .failed,
              !expectsTracks || (tracks.groups.contains(where: { $0.title == "Audio" && $0.options.count == 2 }) &&
                tracks.groups.contains(where: { $0.title == "Subtitles" && !$0.options.isEmpty })) else { return false }
        libraryPlayerReady = true
        return true
    }

    static func fixtureDirectory() -> URL? {
        guard CommandLine.arguments == [CommandLine.arguments[0], "--native-window-smoke"],
              let state = ProcessInfo.processInfo.environment["MEDIAGRABBER_SMOKE_STATE"],
              state.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: state, isDirectory: true)
    }

    static func fixtureURL() -> URL? {
        fixtureDirectory()?.appendingPathComponent("Synthetic Library Fixture.wav")
    }

    static func relinkLibraryFile() -> LibraryFile? {
        guard workspaceDownloadEnabled, let state = fixtureDirectory() else { return nil }
        return LibraryFile(url: state.appendingPathComponent("SyntheticLibrary.json"))
    }

    static func makeDownloadReview() throws -> PreviewState {
        let request = UUID()
        let session = UUID()
        func event(_ type: String, source: UUID?, sequence: Int, payload: [String: Any]) throws -> BackendMessage {
            try BackendMessage.decode(JSONSerialization.data(withJSONObject: [
                "protocol_version": ProtocolContract.version, "kind": "event", "type": type,
                "request_id": request.uuidString, "session_id": session.uuidString, "job_id": NSNull(),
                "source_id": source.map { $0.uuidString as Any } ?? NSNull(),
                "timestamp": "2026-12-19T00:00:00Z", "sequence": sequence, "payload": payload,
            ]))
        }
        var preview = PreviewState()
        preview.begin(request)
        for index in 1...downloadFixtureCount {
            let source = UUID()
            let fields: [String: Any] = [
                "source_id": source.uuidString, "title": "Synthetic clip \(index) — a sample for layout review",
                "uploader": "Synthetic creator", "display_url": "https://example.test/media",
                "original_display_url": "https://example.test/media", "source": "Fixture",
                "collection_title": "Synthetic playlist", "collection_type": "playlist",
                "available_subtitles": [], "automatic_captions": [],
            ]
            preview.accept(try event("analysis.item", source: source, sequence: index, payload: ["item": fields]))
        }
        preview.accept(try event("analysis.completed", source: nil, sequence: downloadFixtureCount + 1,
                                 payload: ["count": downloadFixtureCount, "effective_authentication": "None"]))
        return preview
    }

    static func conversionFixture() -> URL? {
        guard let url = fixtureDirectory()?.appendingPathComponent("Synthetic Conversion Input.mkv"),
              (try? LocalPlayback.checkReadableFile(at: url)) != nil else { return nil }
        return url
    }

    static func runIfRequested(
        journal: TransferJournal?, library: LibraryStore, conversionWorker: WorkerConfiguration?,
        show: @MainActor (Screen, URL?) -> Void
    ) async {
        guard !started, CommandLine.arguments == [CommandLine.arguments[0], "--native-window-smoke"],
              let output = ProcessInfo.processInfo.environment["MEDIAGRABBER_SMOKE_OUTPUT"],
              output.hasPrefix("/") else { return }
        started = true
        do {
            if let revision = Bundle.main.object(forInfoDictionaryKey: "MediaGrabberSourceRevision") as? String,
               revision.utf8.count == 40,
               revision.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
                print("NATIVE_BUILD \(revision)")
            }
            let packaging = conversionFixture() == nil ? "none" : "embedded-worker"
            guard Bundle.main.object(forInfoDictionaryKey: "MediaGrabberBuildPurpose") as? String == "development-preview",
                  Bundle.main.object(forInfoDictionaryKey: "MediaGrabberMediaPackaging") as? String == packaging,
                  (conversionWorker != nil) == (packaging == "embedded-worker") else {
                throw Failure.worker
            }
            print("NATIVE_PACKAGING \(packaging)")
            let window = try await visibleWindow()
            let destination = URL(fileURLWithPath: output, isDirectory: true)
            guard let state = fixtureDirectory() else { throw Failure.worker }
            try await verifyBundledWorker(state: state)
            guard let fixture = fixtureURL() else { throw Failure.library }
            if relinkLibraryFile() != nil {
                let seeded = await library.importSelected([fixture])
                guard seeded?.accepted == [fixture] else { throw Failure.library }
            }
            do {
                let asset = try await LocalPlayback.asset(at: fixture)
                try await LocalPlayback.verifyMutedPlayback(asset)
                print("NATIVE_LIBRARY synthetic PCM playback and seek passed (muted)")
            } catch {
                throw Failure.library
            }
            guard let journal else { throw Failure.history }
            let (completed, output) = try await seedHistory(journal, beside: fixture)
            let shared = try await journal.recentSharedHistory()
            guard shared.entries.count == 1, let earlier = shared.entries.first,
                  earlier.title == "Synthetic earlier download", earlier.legacy, earlier.candidate.original == nil else {
                throw Failure.history
            }
            print("NATIVE_HISTORY synthetic legacy download shown without granting file trust")
            let imported = try await HistoryLibraryImport.run(completed, journal: journal, library: library)
            guard imported == .added([output]),
                  library.catalog.entries.contains(where: { $0.url == output }) else { throw Failure.library }
            print("NATIVE_LIBRARY verified History output imported without copying")
            var screens: [Screen] = [.download, .library, .history]
            var libraryPlayback = fixture
            if let source = conversionFixture() {
                guard let worker = conversionWorker else { throw Failure.worker }
                try await verifyLoopbackDownload(state: state, journal: journal, library: library)
                try await verifyLoopbackBatch(state: state, journal: journal, window: window, destination: destination)
                try await verifyLibraryRelink(fixture, library: library, journal: journal, show: show)
                try await verifyHistoryRefresh(state: state, show: show)
                do {
                    let original = try Data(contentsOf: source)
                    let output = try await NativeLocalConversion.convert(source, in: state, worker: worker)
                    guard try Data(contentsOf: source) == original else { throw Failure.conversion }
                    let asset = try await LocalPlayback.asset(at: output)
                    try await LocalPlayback.verifyMutedPlayback(asset, seekTarget: 0.2)
                    print("NATIVE_CONVERSION playable MP4 verified")
                    try await verifyTrackSelection(asset)
                    print("NATIVE_CONVERSION alternate audio and caption selection verified")
                    guard await ConversionLibraryImport.run(output, to: library) == .added,
                          library.catalog.entries.contains(where: { $0.url == output }) else { throw Failure.library }
                    libraryPlayback = output
                    screens.append(.convert)
                    print("NATIVE_CONVERSION Library reference verified")
                } catch {
                    throw Failure.conversion
                }
            }
            expectsTracks = screens.contains(.convert)
            currentLibraryPreview = libraryPlayback
            for style in [NativeAppearance.light, .dark] {
                let appearanceName = try setCaptureAppearance(style, window: window)
                for screen in screens {
                    libraryPlayerReady = false
                    if screen == .history { historyAttemptMounted = false }
                    show(screen, screen == .library ? libraryPlayback : nil)
                    if screen == .download {
                        for _ in 0..<60 {
                            if downloadPage != nil { break }
                            try await Task.sleep(nanoseconds: 50_000_000)
                        }
                        guard downloadPage != nil else { throw Failure.downloadPage }
                    }
                    if screen == .library {
                        for _ in 0..<60 {
                            if libraryPlayerReady { break }
                            try await Task.sleep(nanoseconds: 50_000_000)
                        }
                        guard libraryPlayerReady else { throw Failure.library }
                    }
                    if screen == .history && expectedHistoryAttempt != nil {
                        for _ in 0..<60 {
                            if historyAttemptMounted { break }
                            try await Task.sleep(nanoseconds: 50_000_000)
                        }
                        guard historyAttemptMounted else { throw Failure.downloadHistory }
                    }
                    try await captureSizes(of: window, appearance: appearanceName, label: "\(screen.rawValue)-\(style.rawValue)", to: destination)
                }
            }
            guard let downloadPage else { throw Failure.downloadPage }
            guard conversionWorkspaceReady == (conversionWorker != nil) else { throw Failure.conversion }
            if expectedHistoryAttempt != nil {
                print("NATIVE_HISTORY completed loopback transfer reached the mounted table")
            }
            print("NATIVE_CONVERT workspace \(conversionWorkspaceReady ? "available" : "unavailable")")
            print("NATIVE_DOWNLOAD table page=\(downloadPage.visible) total=\(downloadPage.total)")
            print("NATIVE_DOWNLOAD populated preview rendered a bounded results page")
            print("NATIVE_LIBRARY embedded playback workspace verified")
            fflush(stdout)
            NSApplication.shared.terminate(nil)
        } catch {
            // Do not serialize raw filesystem errors or environment paths.
            fflush(stdout)
            fputs("MediaGrabber native window smoke failed: \((error as? Failure)?.rawValue ?? "output")\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private static func verifyHistoryRefresh(state: URL, show: @MainActor (Screen, URL?) -> Void) async throws {
        guard let selected = expectedHistoryAttempt else { throw Failure.historyRefresh }
        let staged = state.appendingPathComponent("Synthetic Refresh Records", isDirectory: true)
        let journalDirectory = state.appendingPathComponent("SyntheticHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        let newer = Date.distantFuture
        let encoder = JSONEncoder()
        var added = Set<UUID>()
        // More than one page, so the selected attempt and several temporary
        // rows move to page two while the original records remain on disk.
        for index in 0..<205 {
            let id = UUID()
            let record = TransferJournal.Record(id: id, directory: state.path, started: newer,
                state: .interrupted, files: [], reviewedTitle: "Synthetic refresh item \(index + 1)")
            let url = staged.appendingPathComponent(id.uuidString + ".json")
            try encoder.encode(record).write(to: url, options: .withoutOverwriting)
            added.insert(id)
        }
        historyRefreshFixture = HistoryRefreshFixture(selected: selected, added: added,
                                                      journalDirectory: journalDirectory, stagingDirectory: staged)
        defer {
            historyRefreshFixture = nil
            show(.download, nil)
        }
        show(.history, nil)
        for _ in 0..<160 {
            if historyRefreshReady { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard historyRefreshReady else { throw Failure.historyRefresh }
        print("NATIVE_HISTORY refresh followed selection and restored a valid page")
    }

    private static func verifyLibraryRelink(_ fixture: URL, library: LibraryStore, journal: TransferJournal,
                                            show: @MainActor (Screen, URL?) -> Void) async throws {
        let missing = fixture.deletingLastPathComponent().appendingPathComponent("Synthetic Missing Reference.wav")
        let relocated = fixture.deletingLastPathComponent().appendingPathComponent("Synthetic Relink Target.wav")
        let originalBytes = try Data(contentsOf: fixture)
        try FileManager.default.copyItem(at: fixture, to: relocated)
        let history = try await journal.recover()
        let seeded = await library.importSelected([missing])
        guard seeded?.accepted == [missing] else { throw Failure.libraryRelink }
        libraryRelinkFixture = (missing, relocated)
        defer {
            libraryRelinkFixture = nil
            show(.download, nil)
        }
        show(.library, nil)
        for _ in 0..<120 {
            if libraryRelinkReady { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard libraryRelinkReady, let file = relinkLibraryFile(),
              !library.catalog.entries.contains(where: { $0.url == missing }),
              library.catalog.entries.contains(where: { $0.url == relocated }),
              !FileManager.default.fileExists(atPath: missing.path),
              try Data(contentsOf: relocated) == originalBytes,
              try Data(contentsOf: fixture) == originalBytes,
              try await journal.recover() == history else { throw Failure.libraryRelink }
        let saved = try file.load().entries
        guard saved == library.catalog.entries else { throw Failure.libraryRelink }
        print("NATIVE_LIBRARY unavailable entry relinked without moving media")
    }

    private static func verifyLoopbackDownload(state: URL, journal: TransferJournal,
                                               library: LibraryStore) async throws {
        guard let port = loopbackPort else { throw Failure.downloadAnalysis }
        let input = "http://127.0.0.1:\(port)/synthetic-download.mp4"
        let original = state.appendingPathComponent("Synthetic Conversion Result/Converted.mp4")
        let bytes = try Data(contentsOf: original)
        guard workspaceDownloadEnabled else { throw Failure.downloadAnalysis }
        workspaceDownload = WorkspaceDownload(input: input, parent: state)
        for _ in 0..<550 {
            if workspaceDownloadFinished { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let completed = workspaceDownloadResult else { throw Failure.downloadTransfer }
        guard completed.finalFiles.count == 1, let reported = completed.finalFiles.first,
              try Data(contentsOf: original) == bytes else { throw Failure.downloadTransfer }
        // History names the reserved folder, which can differ from the
        // worker's spelling of the same path under a system alias.
        let downloaded = URL(fileURLWithPath: reported).resolvingSymlinksInPath()
        let path = downloaded.path
        do {
            // yt-dlp can remux the file to add metadata. Verify actual decode
            // and duration rather than requiring identical container bytes.
            let asset = try await LocalPlayback.asset(at: downloaded)
            let duration = try await asset.load(.duration).seconds
            let expectedDuration = try await AVURLAsset(url: original).load(.duration).seconds
            guard duration.isFinite, expectedDuration.isFinite,
                  abs(duration - expectedDuration) < 0.15 else { throw Failure.downloadPlayback }
            try await LocalPlayback.verifyMutedPlayback(asset, seekTarget: 0.2)
        } catch { throw Failure.downloadPlayback }
        do {
            let records = try await journal.recover()
            guard let record = records.first(where: { $0.files == [path] }), record.state == .completed,
                  record.mediaIdentity == nil,
                  try await HistoryLibraryImport.run(record.id, journal: journal, library: library) == .added([downloaded]),
                  library.catalog.entries.contains(where: { $0.url == downloaded }) else { throw Failure.downloadHistory }
            expectedHistoryAttempt = record.id
        } catch { throw Failure.downloadHistory }
        print("NATIVE_DOWNLOAD loopback media verified through packaged worker and History")
        print("NATIVE_DOWNLOAD workspace confirmed transfer retained in History")
    }

    private static func verifyLoopbackBatch(state: URL, journal: TransferJournal, window: NSWindow, destination: URL) async throws {
        guard workspaceDownloadEnabled, let port = loopbackPort else { throw Failure.batchClear }
        let prior = try await journal.recover()
        let priorIDs = Set(prior.map(\.id))
        let root = "http://127.0.0.1:\(port)"
        checkingBatchClear = true
        defer { checkingBatchClear = false }
        workspaceDownload = WorkspaceDownload(
            input: "\(root)/synthetic-download.mp4\n\(root)/synthetic-batch-second.mp4", parent: state, count: 2)
        // Wait for the actual table and its settled receipt, then capture
        // before asking the mounted panel to clear those same rows.
        var finishedReceipt: BatchReceipt?
        for _ in 0..<450 {
            if completedBatchRowsMounted, let receipt = try await journal.latestBatchReceipt(), receipt.state == .finished {
                finishedReceipt = receipt
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let receipt = finishedReceipt,
              receipt.selectedCount == 2, receipt.result.completed == 2 else { throw Failure.batchClear }
        for style in [NativeAppearance.light, .dark] {
            let appearanceName = try setCaptureAppearance(style, window: window)
            try await captureSizes(of: window, appearance: appearanceName, label: "batch-\(style.rawValue)", to: destination)
        }
        batchCapturesFinished = true
        for _ in 0..<60 {
            if batchClearFinished { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard batchClearFinished else { throw Failure.batchClear }
        let after = try await journal.recover()
        guard after.filter({ priorIDs.contains($0.id) }) == prior else { throw Failure.batchClear }
        let completed = after.filter { !priorIDs.contains($0.id) }
        guard completed.count == 2, completed.allSatisfy({ $0.state == .completed && $0.batchID == receipt.id && $0.files.count == 1 }),
              Set(completed.map(\.directory)).count == 2 else { throw Failure.batchClear }
        for record in completed {
            // Checks the current files against evidence written before Clear
            // Completed. No pathname lookup is trusted as proof by itself.
            guard try await journal.checkCompletedFiles(record.id) == .verified else { throw Failure.batchClear }
        }
        print("NATIVE_BATCH cleared 2 completed rows and kept both outputs and History")
    }

    private static func verifyTrackSelection(_ asset: AVAsset) async throws {
        let tracks = await PlaybackTracks.load(for: asset)
        guard let audio = tracks.groups.first(where: { $0.title == "Audio" }),
              audio.options.count == 2,
              let subtitles = tracks.groups.first(where: { $0.title == "Subtitles" }),
              let caption = subtitles.options.first else { throw Failure.conversion }
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.appliesMediaSelectionCriteriaAutomatically = false
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        player.play()
        for _ in 0..<60 {
            if item.status == .readyToPlay { break }
            if item.status == .failed { throw Failure.conversion }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard item.status == .readyToPlay else { throw Failure.conversion }
        player.pause()
        for (index, option) in audio.options.enumerated() {
            try await verifySelection(option, in: audio.source, item: item)
            guard audio.selection(in: item) == .track(index) else { throw Failure.conversion }
        }
        try await verifySelection(caption, in: subtitles.source, item: item)
        if subtitles.source.allowsEmptySelection {
            try await verifySelection(nil, in: subtitles.source, item: item)
            guard subtitles.selection(in: item) == .off else { throw Failure.conversion }
        }
    }

    private static func verifySelection(_ option: AVMediaSelectionOption?, in group: AVMediaSelectionGroup,
                                        item: AVPlayerItem) async throws {
        item.select(option, in: group)
        for _ in 0..<20 {
            if item.currentMediaSelection.selectedMediaOption(in: group) == option { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Failure.conversion
    }

    private static func seedHistory(_ journal: TransferJournal, beside fixture: URL) async throws -> (UUID, URL) {
        let root = fixture.deletingLastPathComponent()
        let completed = try TransferDestination.reserve(in: root)
        let output = completed.directory.appendingPathComponent("Synthetic completed.wav")
        try FileManager.default.copyItem(at: fixture, to: output)
        let pendingID = try await journal.begin(destination: completed)
        guard let evidence = completed.captureEvidence(for: [output.path]) else { throw Failure.history }
        try await journal.complete(pendingID, files: [output.path], fileEvidence: evidence)
        let interrupted = try TransferDestination.reserve(in: root)
        let interruptedID = try await journal.begin(destination: interrupted)
        try Data([1]).write(to: interrupted.directory.appendingPathComponent("synthetic.part"), options: .withoutOverwriting)
        await journal.stopTracking(interruptedID)
        let records = try await journal.recover()
        let verified = try await journal.checkCompletedFiles(pendingID)
        guard records.count == 2, records.contains(where: { $0.id == pendingID && $0.state == .completed }),
              records.contains(where: { $0.id == interruptedID && $0.state == .interrupted }),
              verified == .verified else { throw Failure.history }
        print("NATIVE_HISTORY synthetic completed and interrupted records recovered")
        return (pendingID, output)
    }

    private static func setCaptureAppearance(_ style: NativeAppearance, window: NSWindow) throws -> NSAppearance.Name {
        guard let name = style.appearanceName else { throw Failure.appearance }
        style.apply()
        guard let applied = NSApplication.shared.appearance, applied.name == name else { throw Failure.appearance }
        window.appearance = applied
        return name
    }

    private static func captureSizes(of window: NSWindow, appearance: NSAppearance.Name, label: String, to destination: URL) async throws {
        for (width, height) in [(720, 520), (900, 650), (1180, 820)] {
            window.setContentSize(NSSize(width: width, height: height))
            let view = try await settledContent(of: window, matching: appearance)
            try capture(view, to: destination, filename: "\(label)-\(width)x\(height).png", compact: width == 720)
        }
    }

    private static func capture(_ view: NSView, to destination: URL, filename: String, compact: Bool) throws {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bounds = view.bounds
        let actual = "\(Int(bounds.width))x\(Int(bounds.height))"
        print("NATIVE_LAYOUT \(filename) actual=\(actual) appearance=\(view.effectiveAppearance.name.rawValue)")
        if compact {
            guard (690...770).contains(bounds.width), (480...570).contains(bounds.height) else { throw Failure.geometry }
        } else {
            guard bounds.width >= 850, bounds.height >= 550 else { throw Failure.geometry }
        }
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: bounds) else { throw Failure.image }
        view.cacheDisplay(in: bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure.image }
        try png.write(to: destination.appendingPathComponent(filename), options: .atomic)
        print("NATIVE_WINDOW \(filename) actual=\(actual) pixels=\(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
    }

    private static func verifyBundledWorker(state: URL) async throws {
        guard let configuration = BundledWorker.configuration(
            auxiliaryDirectory: Bundle.main.executableURL?.deletingLastPathComponent(), state: state
        ) else { throw Failure.worker }
        do {
            let reported = try await PreviewService(configuration: configuration).checkRuntime()
            guard DownloadReadiness.packageVersion(reported.ytDlpPackageVersion) != nil else { throw Failure.worker }
            print("NATIVE_WORKER hello/ping/shutdown passed")
        } catch {
            throw Failure.worker
        }
    }

    private static func settledContent(of window: NSWindow, matching appearance: NSAppearance.Name) async throws -> NSView {
        for _ in 0..<12 {
            try await Task.sleep(nanoseconds: 150_000_000)
            guard window.isVisible, let view = window.contentView else { throw Failure.window }
            if view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == appearance { return view }
        }
        let view = window.contentView?.effectiveAppearance.name.rawValue ?? "none"
        print("NATIVE_APPEARANCE expected=\(appearance.rawValue) window=\(window.effectiveAppearance.name.rawValue) content=\(view)")
        throw Failure.appearance
    }

    private static func visibleWindow() async throws -> NSWindow {
        for _ in 0..<100 {
            if let window = NSApplication.shared.windows.first(where: {
                $0.title == "MediaGrabber" && $0.isVisible && $0.screen != nil && $0.contentView != nil
            }) { return window }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw Failure.window
    }

    private enum Failure: String, Error {
        case window, geometry, appearance, image, worker, library, libraryRelink, history, historyRefresh, conversion
        case downloadAnalysis, downloadTransfer, downloadPlayback, downloadHistory, downloadPage, batchClear
    }
}
#endif
