import Darwin
import Foundation
import MorganBackendClient
import XCTest
@testable import MediaGrabber

final class PreviewTests: XCTestCase {
    func testStagedPastePreservesSearchAliasesAndOffersWholeInputGrouping() throws {
        let lines = [":ytwatchlater", "an ordinary search"] + (0..<100).map { "fixture \($0)" }
        let payload = try PreviewState.stagedInput(lines.joined(separator: "\r\n"))
        XCTAssertEqual(payload, lines.joined(separator: "\n"))
        XCTAssertEqual(PreviewState.inputGroups(from: payload)?.flatMap { $0 }, lines)
    }

    func testStagedPasteRejectsHiddenCharactersAndUnsplittableLines() {
        XCTAssertThrowsError(try PreviewState.stagedInput("https://example.test/a\0b")) {
            XCTAssertEqual($0 as? PreviewState.InputIssue, .invalidCharacters)
        }
        XCTAssertThrowsError(try PreviewState.stagedInput(String(repeating: "x", count: 65_537))) {
            XCTAssertEqual($0 as? PreviewState.InputIssue, .tooLarge)
        }
    }

    func testBrowserDropAcceptsWebLinksWithoutRewritingPrivateParameters() throws {
        let raw = "https://example.test/watch?v=fixture&key=sample%23value"
        XCTAssertEqual(try PreviewState.stagedInput(raw, webLinkOnly: true), raw)
        for unsupported in ["file:///tmp/movie.mp4", "custom://example.test/media", "https://user:pass@example.test/media",
                            "https://example.test/first\nhttps://example.test/second", "a search"] {
            XCTAssertThrowsError(try PreviewState.stagedInput(unsupported, webLinkOnly: true)) {
                XCTAssertEqual($0 as? PreviewState.InputIssue, .unsupportedDrop)
            }
        }
    }
    func testHistoryInputRequiresConfirmationToReplaceADraftAndCannotInterruptWork() {
        XCTAssertEqual(PreviewState.historyInputAction(input: "",
                                                       hasInputGroups: false, isBusy: false), .use)
        XCTAssertEqual(PreviewState.historyInputAction(input: "my current searches",
                                                       hasInputGroups: false, isBusy: false), .confirmReplacement)
        XCTAssertEqual(PreviewState.historyInputAction(input: "",
                                                       hasInputGroups: true, isBusy: false), .confirmReplacement)
        XCTAssertEqual(PreviewState.historyInputAction(input: "",
                                                       hasInputGroups: false, isBusy: true), .unavailable)
    }

    func testPublicWatchLaterIsNotReviewableAndRequestsAuthentication() async throws {
        let service = try fixtureService()
        let state = try await service.withReviewedPreview([":ytwatchlater"],
                                                           inactivityNanoseconds: 10_000_000_000) { preview, _ in
            preview.state
        }
        XCTAssertEqual(state.stage, .failed)
        XCTAssertEqual(state.failure, .authenticationRequired)
        XCTAssertTrue(state.tableRows.isEmpty)
        XCTAssertTrue(state.selected.isEmpty)
        XCTAssertNil(state.completedRequestID)
    }

    func testLargePlaylistCrossesRealWorkerPipeWithoutDroppingReviewRows() async throws {
        let service = try fixtureService()
        var state = try await service.withReviewedPreview(["https://example.test/playlist-5000"],
                                                          inactivityNanoseconds: 10_000_000_000) { preview, _ in
            preview.state
        }
        XCTAssertEqual(state.stage, .ready)
        XCTAssertEqual(state.tableRows.map { $0.item.title }, (0..<5000).map { "Playlist clip \($0)" })
        XCTAssertEqual(state.selected.count, 5000)
        XCTAssertEqual(PreviewRow.pageCount(for: state.tableRows.count), 25)
        let firstPage = Set(PreviewRow.page(0, of: state.tableRows).map(\.id))
        state.selectVisible([], visible: firstPage)
        XCTAssertEqual(state.selected.count, 4800)
        XCTAssertTrue(Set(PreviewRow.page(24, of: state.tableRows).map(\.id)).isSubset(of: state.selected))
    }

    func testReviewedMetadataCrossesActualWorkerPipeWithoutAnotherInspection() async throws {
        let state = try await fixtureService().analyse(["https://example.test/reported-details"])
        let item = try XCTUnwrap(state.tableRows.first?.item)
        let details = ReviewedMediaDetails(item)
        XCTAssertEqual(details.durationLabel, "2:05")
        XCTAssertEqual(details.languages(for: .manual), ["fr"])
        XCTAssertEqual(details.languages(for: .automatic), ["de"])
    }

    func testOnDemandInspectionUsesTheSameReviewedWorkerAndReturnsFormatSummary() async throws {
        try await fixtureService().withReviewedPreview(["https://example.test/reported-details"]) { review, owner in
            let row = try XCTUnwrap(review.state.tableRows.first)
            XCTAssertTrue(review.supportsInspection)
            let details = try await review.inspect(row.id, using: owner)
            XCTAssertEqual(details.sourceID, row.id)
            XCTAssertEqual(details.requiredAudioLanguage, true)
            XCTAssertEqual(details.exactStreamSelection, true)
            XCTAssertEqual(details.formats.map(\.height), [720, nil, 360])
            let choices = InspectedStreamChoices(details, preferences: .init(audioFormatID: "a1"))
            XCTAssertEqual(choices.video.map(\.id), ["v1"])
            XCTAssertEqual(choices.audio.map(\.id), ["a1"])
            let combined = InspectedStreamChoices(details, preferences: .init(videoFormatID: "combined"))
            XCTAssertTrue(combined.audio.isEmpty)
            XCTAssertEqual(ReviewedMediaDetails(details).languages(for: .automatic), ["de"])
        }
    }

    func testOverCapacityPlaylistNeverBecomesTransferableInSwiftReview() async throws {
        let state = try await fixtureService().withReviewedPreview(["https://example.test/playlist-5001"],
                                                                        inactivityNanoseconds: 10_000_000_000) { preview, _ in
            preview.state
        }
        XCTAssertEqual(state.stage, .failed)
        XCTAssertEqual(state.failure, .operationFailed("analysis.capacity"))
        XCTAssertTrue(state.tableRows.isEmpty)
        XCTAssertTrue(state.selected.isEmpty)
        XCTAssertNil(state.completedRequestID)
    }

    private func fixtureService() throws -> PreviewService {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        return PreviewService(configuration: WorkerConfiguration(
            executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_subprocess_fixture.py").path],
            workingDirectory: root,
            environment: ["PYTHONPATH": root.appendingPathComponent("src").path, "PYTHONDONTWRITEBYTECODE": "1"]
        ))
    }

    #if DEBUG
    @MainActor
    func testHostedDownloadFixturePresentsCompletedReviewRows() throws {
        let fixture = try NativeWindowSmoke.makeDownloadReview()
        XCTAssertEqual(fixture.stage, .ready)
        XCTAssertEqual(fixture.tableRows.count, 240)
        XCTAssertEqual(fixture.selected.count, 240)
        XCTAssertNotNil(fixture.completedRequestID)
        XCTAssertEqual(fixture.matchingRows("Synthetic creator").count, 240)
        XCTAssertEqual(PreviewRow.page(0, of: fixture.tableRows).count, 200)
        XCTAssertEqual(PreviewRow.page(1, of: fixture.tableRows).count, 40)
    }
    #endif

    func testOversizedLineCountCanBeSplitWithoutReorderingOrDroppingInput() throws {
        let lines = (0..<215).map { $0 == 103 ? "Search 0" : "Search \($0)" }
        let input = lines.joined(separator: "\r\n")
        let groups = try XCTUnwrap(PreviewState.inputGroups(from: input))
        XCTAssertEqual(groups.map(\.count), [100, 100, 15])
        XCTAssertEqual(groups.flatMap { $0 }, lines)
        XCTAssertTrue(groups.allSatisfy { PreviewState.inputIssue($0) == nil })
        XCTAssertNil(PreviewState.inputGroups(from: "one playlist URL"))
        let giantLine = String(repeating: "x", count: PreviewState.maximumSingleInputBytes + 1)
        XCTAssertNil(PreviewState.inputGroups(from: input + "\n" + giantLine))
    }

    func testInputGroupingKeepsUnicodeLinesWholeWithinEncodedByteBudget() throws {
        let lines = (0..<5).map { "\($0) " + String(repeating: "🎵", count: 16_000) }
        let groups = try XCTUnwrap(PreviewState.inputGroups(from: lines.joined(separator: "\n")))
        XCTAssertEqual(groups.map(\.count), [2, 2, 1])
        XCTAssertEqual(groups.flatMap { $0 }, lines)
        for group in groups {
            XCTAssertLessThanOrEqual(group.joined(separator: "\n").utf8.count, PreviewState.maximumInputBytes)
        }
        XCTAssertEqual(PreviewState.inputIssue(["visible\u{0000}hidden"]), .invalidCharacters)
        XCTAssertNil(PreviewState.inputGroups(from: Array(repeating: "visible\u{001b}", count: 101).joined(separator: "\n")))
    }

    func testRetryGroupingSplitsWholeInputsWithoutSplittingRemotePlaylistContents() throws {
        let inputs = [":ytwatchlater", "Artist - track", "https://example.test/playlist", "Artist - track", "Été"]
        let groups = try XCTUnwrap(PreviewState.smallerGroups(inputs))
        XCTAssertEqual(groups.map(\.count), [3, 2])
        XCTAssertEqual(groups.flatMap { $0 }, inputs)
        XCTAssertNil(PreviewState.smallerGroups([inputs[2]]))
        XCTAssertNil(PreviewState.smallerGroups([inputs[0], "hidden\u{001b}"]))
    }

    func testMissingWorkerToolsRejectExplicitConversionBeforeReservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = UUID(), source = UUID()
        var state = PreviewState()
        state.begin(request)
        state.accept(try item(request, source: source, origin: "https://example.test/item"))
        state.accept(try completion(request, count: 1))
        let preview = ReviewedPreview(state: state, requestID: request, mediaToolsPresent: ["ffmpeg": false, "ffprobe": true])
        let journal = TransferJournal(directory: root.appendingPathComponent("journal"))
        do {
            _ = try await ReviewedTransfer.one(selection: state, sourceID: source, preview: preview, owner: BackendClient(),
                parent: root, journal: journal, preferences: .init(output: .mp3))
            XCTFail("Explicit conversion should be held before creating any destination")
        } catch ReviewedTransfer.PreparationFailure.mediaToolsUnavailable {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        XCTAssertFalse(TransferPreferences().requiresUnavailableMediaTools(preview.mediaToolsPresent))
        XCTAssertFalse(TransferPreferences(output: .mp3).requiresUnavailableMediaTools(nil))
    }
    func testNativeAuthenticationIsExplicitAndClearsFileAndProfileReferences() {
        var config = AnalysisConfiguration()
        config.cookiesFile = "/fixture/stale.txt"
        config.browserProfile = "/fixture/profile"
        NativeAuthentication(allowBrowserSession: true, browser: .firefox).apply(to: &config)
        XCTAssertEqual(config.authenticationMode, "Browser Cookies")
        XCTAssertEqual(config.cookiesBrowser, "Firefox")
        XCTAssertNil(config.cookiesFile)
        XCTAssertNil(config.browserProfile)
        NativeAuthentication().apply(to: &config)
        XCTAssertEqual(config.authenticationMode, "None")
        XCTAssertNil(config.cookiesBrowser)
        let file = URL(fileURLWithPath: "/fixture/export.txt")
        NativeAuthentication(allowBrowserSession: true, importedFile: file).apply(to: &config)
        XCTAssertEqual(config.authenticationMode, "Imported cookies.txt")
        XCTAssertEqual(config.cookiesFile, file.path)
        XCTAssertNil(config.cookiesBrowser)
        var companion = NativeAuthentication(allowBrowserSession: true, browser: .firefox, importedFile: file)
        companion.selectSavedCompanion()
        companion.apply(to: &config)
        XCTAssertEqual(config.authenticationMode, "YouTube Companion")
        XCTAssertTrue(companion.usesAuthentication)
        XCTAssertFalse(companion.allowBrowserSession)
        XCTAssertNil(companion.importedFile)
        XCTAssertNil(config.cookiesBrowser)
        XCTAssertNil(config.cookiesFile)
        companion.clearChoice()
        companion.apply(to: &config)
        XCTAssertEqual(config.authenticationMode, "None")
        XCTAssertFalse(companion.usesAuthentication)
    }

    func testPreviewAuthenticationDisplaysOnlyRecognizedWorkerModes() throws {
        let modes: [(String, NativeAuthentication.ReviewAccess)] = [
            ("None", .publicSession), ("Browser Cookies", .browserSession), ("YouTube Companion", .savedCompanion),
            ("Imported cookies.txt", .cookieExport), ("untrusted fixture detail", .unknown)
        ]
        for (reported, expected) in modes {
            let request = UUID()
            var state = PreviewState()
            state.begin(request)
            XCTAssertNil(state.reviewAccess)
            state.accept(try completion(request, count: 0, authentication: reported))
            XCTAssertEqual(state.reviewAccess, expected)
            XCTAssertFalse(expected.message.contains("untrusted fixture detail"))
            state.begin(UUID())
            XCTAssertNil(state.reviewAccess)
        }
    }
    func testNativeConnectionOnlyAcceptsNonSecretEndpoints() throws {
        let system = try XCTUnwrap(NativeConnection(mode: .system, host: "ignored", port: "ignored").configuration)
        XCTAssertEqual(system.mode, "System / Proton VPN")
        XCTAssertEqual(system.host, "")
        XCTAssertNil(NativeConnection(mode: .http, host: "user:pass@example.test", port: "8080").configuration)
        XCTAssertNil(NativeConnection(mode: .socks, host: "127.0.0.1", port: "65536").configuration)
        XCTAssertNil(NativeConnection(mode: .socks, host: "127.0.0.1", port: "+1080").configuration)
        let socks = try XCTUnwrap(NativeConnection(mode: .socks, host: "127.0.0.1", port: "1080").configuration)
        XCTAssertEqual(socks.mode, "Custom SOCKS5 Proxy")
        XCTAssertEqual(socks.port, 1080)
        let tor = try XCTUnwrap(NativeConnection(mode: .externalTor, host: "example.test", port: "8080").configuration)
        XCTAssertEqual(tor.mode, "External Tor")
        XCTAssertEqual(tor.host, "127.0.0.1")
        XCTAssertEqual(tor.port, 9150)
        XCTAssertNil(NativeConnection(mode: .externalTor, torPort: "0").configuration)
    }
    func testReviewedBatchDeduplicatesAndCompletesTwoSequentialWorkerRequests() async throws {
        try await checkReviewedBatch()
    }

    func testNativeFormatPreferencesKeepDefaultsAndIgnoreVideoQualityForAudio() {
        let defaults = TransferPreferences().options(downloadDir: "/fixture")
        XCTAssertNil(defaults.quality)
        XCTAssertNil(defaults.container)
        XCTAssertNil(defaults.audioFormat)
        XCTAssertNil(defaults.subtitleLanguage)
        XCTAssertNil(defaults.embedSubtitles)
        let audio = TransferPreferences(quality: .hd, output: .m4a).options(downloadDir: "/fixture")
        XCTAssertEqual(audio.audioFormat, "M4A")
        XCTAssertNil(audio.quality)
        XCTAssertNil(audio.destinationInode)
        let incompatible = TransferPreferences(output: .mp3, subtitles: .embed)
        XCTAssertFalse(incompatible.subtitlesAreValid)
        XCTAssertNil(incompatible.options(downloadDir: "/fixture").embedSubtitles)
        let invalid = TransferPreferences(subtitles: .sidecar, subtitleLanguage: ".*")
        XCTAssertFalse(invalid.subtitlesAreValid)
        let normal = TransferPreferences(subtitles: .embed, subtitleLanguage: "es-419")
        XCTAssertEqual(normal.options(downloadDir: "/fixture").subtitleLanguage, "es-419")
        XCTAssertEqual(normal.options(downloadDir: "/fixture").embedSubtitles, true)
    }

    func testNativePreferencesRestoreAndNeverPersistArbitrarySubtitleText() throws {
        let configured = TransferPreferences(quality: .compact, output: .mkv, subtitles: .sidecar,
                                             subtitleSource: .automatic, subtitleLanguage: "zh-Hant")
        XCTAssertEqual(TransferPreferences.restore(try XCTUnwrap(configured.savedData())), configured)
        let pasted = "https://example.test/private?token=fixture"
        XCTAssertNil(TransferPreferences(subtitles: .sidecar, subtitleLanguage: pasted).savedData())
        let inactive = TransferPreferences(subtitleLanguage: pasted)
        let encoded = try XCTUnwrap(inactive.savedData())
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("example.test"))
        XCTAssertEqual(TransferPreferences.restore(encoded), .init())
        XCTAssertEqual(TransferPreferences.restore(Data(repeating: 32, count: 1025)), .init())
        XCTAssertEqual(TransferPreferences.restore(Data("{bad".utf8)), .init())
    }

    func testReviewedBatchContinuesAfterCorrelatedFailureAndKeepsFailedAttempt() async throws {
        try await checkReviewedBatch(failFirst: true)
    }

    func testReviewedBatchStopsWhenItsConfirmedParentIsReplaced() async throws {
        try await checkReviewedBatch(replaceParent: true)
    }

    func testReviewedBatchPausesBetweenSavedItemsAndResumes() async throws {
        try await checkReviewedBatch(pauseBatch: true)
    }

    func testCancellingSelectedWaitingItemNeverStartsItOrCreatesAnAttempt() async throws {
        try await checkReviewedBatch(cancelWaiting: true)
    }

    func testCancellingAllRemainingItemsFinishesPausedBatchWithoutAnotherAttempt() async throws {
        let finished = expectation(description: "Batch finishes after cancelling the waiting item")
        let operation = Task {
            defer { finished.fulfill() }
            try await checkReviewedBatch(pauseBatch: true, cancelAllPaused: true)
        }
        await fulfillment(of: [finished], timeout: 15)
        operation.cancel()
        try await operation.value
    }

    func testStoppingPausedReviewedBatchPreservesFirstItemAndNeverStartsSecond() async throws {
        try await checkReviewedBatch(pauseBatch: true, stopPaused: true)
    }

    func testCancellingNextPausedItemSavesItAndWaitsForExplicitResumeBeforeThird() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let journal = TransferJournal(directory: parent.appendingPathComponent("journal"))
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        environment["MEDIAGRABBER_FIXTURE_BATCH"] = "distinct"
        let service = PreviewService(configuration: WorkerConfiguration(executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_transfer_fixture.py").path],
            workingDirectory: root, environment: environment))
        let complete = expectation(description: "Paused batch finishes after explicit resume")
        let work = Task {
            defer { complete.fulfill() }
            return try await service.withReviewedPreview(["https://example.test/reviewed-fixture"]) { preview, owner in
                let rows = preview.state.tableRows
                XCTAssertEqual(rows.count, 3)
                let middle = try XCTUnwrap(rows.dropFirst().first?.id)
                let review = try ArchiveBatchReview.evaluate(rows.map { $0.item.mediaIdentity }, active: []) { _ in .new }
                let pause = await MainActor.run { BatchPause() }
                let run = await MainActor.run {
                    BatchRun(items: rows.map { .init(id: $0.id, title: $0.item.title, initial: .waiting) })
                }
                return try await ReviewedTransfer.batch(selection: preview.state, preview: preview, owner: owner,
                    parent: parent, journal: journal, confirmed: .init(request: preview.requestID, sources: rows.map(\.id), review: review),
                    pause: pause, run: run, batchPaused: {
                        if run.cancelledCount == 0 {
                            XCTAssertEqual(run.cancelWaiting([middle], notifying: pause), 1)
                        } else {
                            Task { @MainActor in
                                defer { pause.resume() }
                                let saved = try? await journal.latestBatchReceipt()
                                XCTAssertEqual(saved?.state, .running)
                                XCTAssertEqual(saved?.result, .init(completed: 1, cancelled: 1))
                                let attempts = try? await journal.recover()
                                XCTAssertEqual(attempts?.count, 1)
                            }
                        }
                    }, itemStarted: { index, _, _ in
                        if index == 1 { pause.pause() }
                    })
            }
        }
        await fulfillment(of: [complete], timeout: 15)
        work.cancel()
        let result = try await work.value
        XCTAssertEqual(result, .init(completed: 2, cancelled: 1))
        let records = try await journal.recover()
        XCTAssertEqual(Set(records.compactMap(\.mediaIdentity)), ["v1:youtube:AbCdEF123_-", "v1:youtube:CBCDEFGHIJK"])
    }

    func testExplicitBatchForceRedownloadsVerifiedCopyButKeepsHeldAndRepeatedItemsOut() async throws {
        try await checkReviewedBatch(holdSecond: true, forceVerified: true)
    }

    func testExplicitBatchForceStillHoldsACopyChangedSinceReview() async throws {
        try await checkReviewedBatch(holdSecond: true, forceVerified: true, changeVerifiedCopy: true)
    }

    @MainActor
    private final class BatchUpdates {
        var events: [BatchRun.Update] = []
    }

    func testReviewedBatchStopsForSignInAndRecordsWhy() async throws {
        try await checkReviewedBatch(authFailure: true)
    }

    func testCancellingBatchBeforeFirstWorkerRequestDoesNotStartLaterItems() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = UUID()
        var generated = PreviewState()
        generated.begin(request)
        generated.accept(try item(request, source: UUID(), origin: "https://example.test/first"))
        generated.accept(try item(request, source: UUID(), origin: "https://example.test/second"))
        generated.accept(try completion(request, count: 2))
        let state = generated
        let review = try ArchiveBatchReview.evaluate([nil, nil], active: []) { _ in .new }
        let journal = TransferJournal(directory: root.appendingPathComponent("journal"))
        let task = Task {
            // Cancel the task itself deterministically, without a timing race
            // or a worker that could write files after the assertion.
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ReviewedTransfer.batch(selection: state, preview: .init(state: state, requestID: request),
                owner: BackendClient(), parent: root, journal: journal,
                confirmed: .init(request: request, sources: state.tableRows.map(\.id), review: review))
        }
        do {
            _ = try await task.value
            XCTFail("A stopped sequence must not start a subsequent transfer")
        } catch let failure as ReviewedTransfer.BatchInterrupted {
            XCTAssertTrue(failure.cancelled)
            XCTAssertEqual(failure.selectedCount - failure.result.accountedFor, 2)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testReviewedBatchDoesNotStartAnItemHeldAtConfirmation() async throws {
        try await checkReviewedBatch(holdSecond: true)
    }

    private func checkReviewedBatch(failFirst: Bool = false, holdSecond: Bool = false,
                                    authFailure: Bool = false, replaceParent: Bool = false,
                                    forceVerified: Bool = false, changeVerifiedCopy: Bool = false,
                                    pauseBatch: Bool = false, stopPaused: Bool = false, cancelWaiting: Bool = false,
                                    cancelAllPaused: Bool = false) async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: output) }
        let journal = TransferJournal(directory: output.appendingPathComponent("journal"))
        let destination = output.appendingPathComponent("selected", isDirectory: true)
        let relocated = output.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let original: URL?
        if forceVerified {
            let prior = try TransferDestination.reserve(in: output)
            let file = prior.directory.appendingPathComponent("previously-downloaded.mp4")
            try Data([7, 8, 9]).write(to: file)
            let id = try await journal.begin(destination: prior, mediaIdentity: "v1:youtube:AbCdEF123_-")
            let evidence = try XCTUnwrap(prior.captureEvidence(for: [file.path]))
            try await journal.complete(id, files: [file.path], fileEvidence: evidence)
            original = file
        } else { original = nil }
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        environment["MEDIAGRABBER_FIXTURE_BATCH"] = "1"
        environment["MEDIAGRABBER_FIXTURE_BATCH_FAILURE"] = authFailure ? "auth" : (failFirst ? "1" : "0")
        environment["MEDIAGRABBER_FIXTURE_ROUTE"] = "socks5h://127.0.0.1:1080"
        environment["MEDIAGRABBER_FIXTURE_BROWSER"] = "Firefox"
        environment["MEDIAGRABBER_FIXTURE_FORMAT"] = "mkv720"
        let service = PreviewService(configuration: WorkerConfiguration(
            executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_transfer_fixture.py").path],
            workingDirectory: root, environment: environment
        )).using(try XCTUnwrap(NativeConnection(mode: .socks, host: "127.0.0.1", port: "1080").configuration),
                 authentication: .init(allowBrowserSession: true, browser: .firefox))
        let firstStart = changeVerifiedCopy ? nil : expectation(description: "First eligible transfer starts")
        let oneAttempt = holdSecond || authFailure || replaceParent || stopPaused || cancelWaiting || cancelAllPaused
        let secondStart = oneAttempt ? nil : expectation(description: "Second eligible transfer starts")
        let paused = pauseBatch ? expectation(description: "Batch reaches the pause boundary") : nil
        let pause = pauseBatch ? await MainActor.run { BatchPause() } : nil
        let updates = await MainActor.run { BatchUpdates() }
        do {
            // Stopping cancels the batch's own task, not the relaunch checks below.
            let work = Task { try await service.withReviewedPreview(["https://example.test/reviewed-fixture"]) { preview, owner in
                XCTAssertEqual(preview.state.selected.count, 3)
                let rows = preview.state.tableRows
                let override = try XCTUnwrap(rows.last?.id)
                let edit = try XCTUnwrap(TransferPreferences.OverrideEdit(request: preview.requestID,
                    selected: preview.state.selected, visible: [override]))
                let overrides = try XCTUnwrap(edit.updated([:], using: .init(output: .mp3, audioFormatID: "fixture-audio"), current: edit))
                let review = try ArchiveBatchReview.evaluate(rows.map { $0.item.mediaIdentity }, active: []) {
                    if forceVerified && $0 == "v1:youtube:AbCdEF123_-" { return .existing }
                    return holdSecond && $0 == "v1:youtube:BBCDEFGHIJK" ? .needsVerification : .new
                }
                let run: BatchRun? = (cancelWaiting || cancelAllPaused) ? await MainActor.run {
                    BatchRun(items: zip(rows, review.decisions).map { row, decision in
                        .init(id: row.id, title: row.item.title, initial: .init(decision: decision, forceVerified: false))
                    })
                } : nil
                return try await ReviewedTransfer.batch(selection: preview.state, preview: preview, owner: owner,
                    parent: destination, journal: journal,
                    confirmed: .init(request: preview.requestID, sources: rows.map(\.id), review: review),
                    preferences: .init(quality: .compact, output: .mkv, subtitles: .sidecar,
                                       subtitleSource: .automatic, subtitleLanguage: "zh-Hant"),
                    overrides: overrides, forceVerified: forceVerified,
                    pause: pause, run: run, batchPaused: {
                        paused?.fulfill()
                        if stopPaused {
                            withUnsafeCurrentTask { $0?.cancel() }
                        } else if cancelAllPaused, let run {
                            XCTAssertEqual(run.cancelWaiting(run.allWaiting, notifying: pause), 1)
                        } else {
                            Task { @MainActor in
                                defer { pause?.resume() }
                                do {
                                    let receipt = try await journal.latestBatchReceipt()
                                    XCTAssertEqual(receipt?.state, .running)
                                    XCTAssertEqual(receipt?.result.completed, 1)
                                    let records = try await journal.recover()
                                    XCTAssertEqual(records.map(\.state), [.completed])
                                    XCTAssertEqual(updates.events.map(\.status), [.checking, .downloading, .completed])
                                } catch { XCTFail("Couldn’t read the paused batch: \(error)") }
                            }
                        }
                    },
                    itemStarted: { index, total, _ in
                        XCTAssertEqual(total, holdSecond ? 1 : 2)
                        if index == 1, let firstStart {
                            pause?.pause()
                            if cancelWaiting, let run {
                                XCTAssertEqual(run.cancelWaiting([rows[0].id, rows[1].id, rows[2].id]), 1)
                            }
                            firstStart.fulfill()
                        }
                        else if index == 2, let secondStart { secondStart.fulfill() }
                        else { XCTFail("Skipped or held item was counted as a transfer") }
                    }, itemUpdated: { update in
                        updates.events.append(update)
                    }, batchProgress: { progress in
                        if changeVerifiedCopy, progress.result.held == 1, let original {
                            do { try Data([7, 8, 0]).write(to: original) }
                            catch { XCTFail("Couldn’t change the verified fixture: \(error)") }
                        }
                        if replaceParent && progress.result.completed == 1 {
                            do {
                                try FileManager.default.moveItem(at: destination, to: relocated)
                                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                            } catch { XCTFail("Couldn’t replace fixture destination: \(error)") }
                        }
                    })
            } }
            let result = try await work.value
            XCTAssertFalse(authFailure || replaceParent || stopPaused)
            XCTAssertEqual(result, .init(completed: changeVerifiedCopy ? 0 : ((holdSecond || failFirst || cancelWaiting || cancelAllPaused) ? 1 : 2),
                                         held: changeVerifiedCopy ? 2 : (holdSecond ? 1 : 0), repeated: 1,
                                         failed: failFirst ? 1 : nil, cancelled: cancelWaiting || cancelAllPaused ? 1 : nil))
            let receipt = try await journal.latestBatchReceipt()
            XCTAssertEqual(receipt?.state, .finished)
            XCTAssertEqual(receipt?.result, result)
        } catch let interruption as ReviewedTransfer.BatchInterrupted {
            let receipt = try await journal.latestBatchReceipt()
            XCTAssertEqual(receipt?.state, .interrupted)
            if stopPaused {
                XCTAssertTrue(interruption.cancelled)
                XCTAssertEqual(interruption.result, .init(completed: 1, repeated: 1))
                XCTAssertEqual(receipt?.interruption, .stopped)
            } else if replaceParent {
                XCTAssertEqual(interruption.result, .init(completed: 1, repeated: 1))
                XCTAssertTrue(interruption.message.contains("folder"))
                XCTAssertEqual(receipt?.interruption, .transfer)
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
                let attempts = try FileManager.default.contentsOfDirectory(at: relocated, includingPropertiesForKeys: nil)
                XCTAssertEqual(attempts.count, 1)
                let saved = try XCTUnwrap(attempts.first).appendingPathComponent("reviewed-fixture.mp4")
                XCTAssertEqual(try Data(contentsOf: saved), Data("synthetic transfer".utf8))
            } else {
                XCTAssertTrue(authFailure)
                XCTAssertTrue(interruption.needsAuthentication)
                XCTAssertTrue(interruption.message.contains("Authentication"))
                XCTAssertFalse(interruption.message.contains("Enable a signed-in browser"))
                XCTAssertEqual(interruption.result, .init(repeated: 1))
                XCTAssertEqual(receipt?.interruption, .authentication)
            }
        }
        let starts = [firstStart, secondStart, paused].compactMap { $0 }
        if !starts.isEmpty { await fulfillment(of: starts, timeout: 1) }
        let reopened = TransferJournal(directory: output.appendingPathComponent("journal"))
        let latest = try await reopened.latestBatchReceipt()
        let receiptID = try XCTUnwrap(latest?.id)
        let records = try await reopened.recover()
        let fresh = try TransferJournal.Record.batchFreshReview(records, receipt: XCTUnwrap(latest))
        XCTAssertEqual(fresh?.links ?? [], failFirst || authFailure ? ["https://www.youtube.com/watch?v=AbCdEF123_-"] : [])
        let plan = try await reopened.batchPlan(for: receiptID)
        let interrupted = authFailure || replaceParent || stopPaused
        // A failed item can still need its saved choice after the batch ends.
        XCTAssertEqual(plan?.identities, interrupted || failFirst ? ["v1:youtube:AbCdEF123_-", "v1:youtube:BBCDEFGHIJK"] : nil)
        if interrupted {
            let recovered = try TransferJournal.Record.batchFreshReview(records, receipt: XCTUnwrap(latest), plan: plan)
            XCTAssertEqual(recovered?.links, (authFailure ? ["https://www.youtube.com/watch?v=AbCdEF123_-"] : [])
                + ["https://www.youtube.com/watch?v=BBCDEFGHIJK"])
        }
        let events = await MainActor.run { updates.events }
        let expectedStatuses: [BatchRun.Status]
        if changeVerifiedCopy { expectedStatuses = [.checking, .held] }
        else if authFailure { expectedStatuses = [.checking, .downloading] }
        else if replaceParent { expectedStatuses = [.checking, .downloading, .completed, .checking] }
        else if holdSecond || stopPaused || cancelWaiting || cancelAllPaused { expectedStatuses = [.checking, .downloading, .completed] }
        else { expectedStatuses = [.checking, .downloading, failFirst ? .failed : .completed,
                                    .checking, .downloading, .completed] }
        XCTAssertEqual(events.map(\.status), expectedStatuses)
        XCTAssertEqual(Set(events.map(\.id)).count, oneAttempt && !replaceParent ? 1 : 2)
        let attempts = changeVerifiedCopy ? 0 : (oneAttempt ? 1 : 2)
        XCTAssertEqual(records.count, attempts + (forceVerified ? 1 : 0))
        XCTAssertEqual(records.compactMap(\.batchID), Array(repeating: receiptID, count: attempts))
        if let original { XCTAssertEqual(try Data(contentsOf: original), Data([7, 8, changeVerifiedCopy ? 0 : 9])) }
        XCTAssertEqual(records.filter { $0.state == .completed && $0.archiveAttempt != nil }.count,
                       (authFailure || changeVerifiedCopy) ? 0 : ((failFirst || oneAttempt) ? 1 : 2))
        XCTAssertEqual(records.filter { $0.state == .interrupted }.count, failFirst || authFailure ? 1 : 0)
        XCTAssertEqual(records.compactMap(\.failureKind), authFailure ? [.authentication] : (failFirst ? [.download] : []))
        XCTAssertTrue(records.filter(\.hasConfirmedFailure).allSatisfy { $0.files.isEmpty && $0.archiveAttempt == nil })
        XCTAssertEqual(Set(records.map(\.directory)).count, records.count)
    }

    func testNonArchiveTransferCanBeVerifiedAndImportedWithoutGainingDuplicateIdentity() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: output) }
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        environment["MEDIAGRABBER_FIXTURE_WITHOUT_IDENTITY"] = "1"
        let journal = TransferJournal(directory: output.appendingPathComponent("journal"))
        let service = PreviewService(configuration: WorkerConfiguration(executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_transfer_fixture.py").path],
            workingDirectory: root, environment: environment))
        let result = try await service.withReviewedPreview(["https://example.test/reviewed-fixture"]) { preview, owner in
            try await ReviewedTransfer.one(selection: preview.state, sourceID: XCTUnwrap(preview.state.selected.first),
                preview: preview, owner: owner, parent: output, journal: journal)
        }
        let records = try await journal.recover()
        let record = try XCTUnwrap(records.first)
        XCTAssertNil(record.mediaIdentity)
        XCTAssertEqual(record.fileEvidence?.map(\.path), result.finalFiles)
        let checked = try await journal.checkedCompletedFiles(record.id)
        XCTAssertEqual(checked.status, .verified)
        let library = await MainActor.run { LibraryStore(file: nil) }
        let imported = try await HistoryLibraryImport.addVerified(checked, to: library)
        XCTAssertEqual(imported, .added(result.finalFiles.map { URL(fileURLWithPath: $0) }))
    }

    func testReviewedItemTransfersThroughSameActualWorker() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: output) }
        let journal = TransferJournal(directory: output.appendingPathComponent("journal"))
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        let service = PreviewService(configuration: WorkerConfiguration(
            executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_transfer_fixture.py").path],
            workingDirectory: root, environment: environment
        ))
        let result = try await service.withReviewedPreview(["https://example.test/reviewed-fixture"]) { preview, owner in
            let source = try XCTUnwrap(preview.state.selected.first)
            let completed = try await ReviewedTransfer.one(selection: preview.state, sourceID: source, preview: preview, owner: owner,
                                                  parent: output, journal: journal,
                                                  timeoutNanoseconds: 10_000_000_000)
            do {
                _ = try await ReviewedTransfer.one(selection: preview.state, sourceID: source, preview: preview,
                    owner: owner, parent: output, journal: journal, timeoutNanoseconds: 10_000_000_000)
                XCTFail("The same reviewed item must not download twice")
            } catch let held as ReviewedTransfer.Held {
                XCTAssertEqual(held.reason, .existing)
            }
            return completed
        }
        let reopened = TransferJournal(directory: output.appendingPathComponent("journal"))
        let recovered = try await reopened.recover()
        let folder = try XCTUnwrap(recovered.first?.directory)
        let expected = URL(fileURLWithPath: folder).appendingPathComponent("reviewed-fixture.mp4")
        XCTAssertEqual(result.status, "Completed")
        XCTAssertEqual(result.finalFiles, [expected.path])
        XCTAssertEqual(try Data(contentsOf: expected), Data("synthetic transfer".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path)
            .filter { $0.hasPrefix("MediaGrabber-") }.count, 1)
        XCTAssertEqual(recovered.map(\.state), [.completed])
        XCTAssertEqual(recovered.first?.itemLabel, "Reviewed fixture")
        XCTAssertEqual(recovered.first?.files, [expected.path])
        XCTAssertEqual(recovered.first?.mediaIdentity, "v1:youtube:AbCdEF123_-")
        XCTAssertNotNil(recovered.first?.archiveAttempt)
        XCTAssertNil(recovered.first?.batchID)
        XCTAssertEqual(recovered.first?.fileEvidence, [.init(path: expected.path, size: 18,
            sha256: "58ef2f611076515f93449205283defa086277bd1d3ec3555bdb23cecd06513ee")])
    }

    func testCancelReviewedTransferRetainsPartialAndRecoversInterrupted() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: output) }
        let journalPath = output.appendingPathComponent("journal")
        let journal = TransferJournal(directory: journalPath)
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        environment["MEDIAGRABBER_FIXTURE_INTERRUPT"] = "1"
        let service = PreviewService(configuration: WorkerConfiguration(
            executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_transfer_fixture.py").path],
            workingDirectory: root, environment: environment
        ))
        let progress = expectation(description: "The worker wrote its partial file")
        progress.assertForOverFulfill = false
        let stopped = expectation(description: "The worker acknowledged cooperative cancellation")
        let transfer = Task {
            try await service.withReviewedPreview(["https://example.test/reviewed-fixture"]) { preview, owner in
                let source = try XCTUnwrap(preview.state.selected.first)
                let stop = TransferStop(owner: owner)
                return try await ReviewedTransfer.one(
                    selection: preview.state, sourceID: source, preview: preview, owner: owner,
                    parent: output, journal: journal, stop: stop, timeoutNanoseconds: 10_000_000_000
                ) { _ in
                    progress.fulfill()
                    Task {
                        let result = await stop.request()
                        if case .requested = result { stopped.fulfill() }
                    }
                }
            }
        }
        await fulfillment(of: [progress, stopped], timeout: 6)
        do {
            _ = try await transfer.value
            XCTFail("A cancelled transfer must not report completion")
        } catch BackendError.cancelled {
            // The terminal cancelled event interrupts the journal, not a forced task abort.
        }
        let recovered = try await TransferJournal(directory: journalPath).recover()
        XCTAssertEqual(recovered.map(\.state), [.interrupted])
        XCTAssertEqual(recovered.first?.itemLabel, "Reviewed fixture")
        XCTAssertEqual(TransferJournal.Record.matching(recovered, query: "reviewed fixture").count, 1)
        XCTAssertTrue(recovered.allSatisfy { $0.files.isEmpty })
        let folder = try XCTUnwrap(recovered.first?.directory)
        let partial = URL(fileURLWithPath: folder).appendingPathComponent("reviewed-fixture.mp4.part")
        XCTAssertEqual(try Data(contentsOf: partial), Data("synthetic partial".utf8))
    }

    func testSlowTransferCanCompleteBeyondTheInactivityLimitWhileBytesAdvance() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: output) }
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        environment["MEDIAGRABBER_FIXTURE_SLOW_PROGRESS"] = "1"
        let journal = TransferJournal(directory: output.appendingPathComponent("journal"))
        let service = PreviewService(configuration: WorkerConfiguration(executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_transfer_fixture.py").path],
            workingDirectory: root, environment: environment))
        let completed = try await service.withReviewedPreview(["https://example.test/reviewed-fixture"]) { preview, owner in
            try await ReviewedTransfer.one(selection: preview.state, sourceID: XCTUnwrap(preview.state.selected.first),
                preview: preview, owner: owner, parent: output, journal: journal, timeoutNanoseconds: 3_000_000_000)
        }
        XCTAssertEqual(completed.status, "Completed")
        XCTAssertEqual(completed.finalFiles.count, 1)
    }

    func testTimedOutTransferReapsStubbornWorkerBeforeReleasingLease() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: output) }
        let pidFile = output.appendingPathComponent("worker.pid")
        let journal = TransferJournal(directory: output.appendingPathComponent("journal"),
            sharedArchive: SharedArchiveReader(database: output.appendingPathComponent("downloads.sqlite3")))
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        environment["MEDIAGRABBER_FIXTURE_STUBBORN_PID"] = pidFile.path
        let service = PreviewService(configuration: WorkerConfiguration(
            executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_transfer_fixture.py").path],
            workingDirectory: root, environment: environment
        ))
        do {
            _ = try await service.withReviewedPreview(["https://example.test/reviewed-fixture"]) { preview, owner in
                let source = try XCTUnwrap(preview.state.selected.first)
                do {
                    return try await ReviewedTransfer.one(selection: preview.state, sourceID: source, preview: preview,
                        owner: owner, parent: output, journal: journal, timeoutNanoseconds: 3_000_000_000)
                } catch BackendError.timeout {
                    // Assert inside the scope, before PreviewService can run its own cleanup.
                    let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .ascii)))
                    XCTAssertGreaterThan(pid, 0)
                    if pid > 0 {
                        let running = kill(pid, 0)
                        let status = errno
                        XCTAssertEqual(running, -1)
                        XCTAssertEqual(status, ESRCH)
                    }
                    let history = try await journal.recover()
                    XCTAssertEqual(history.map(\.state), [.interrupted])
                    let leaseName = "v1:youtube:AbCdEF123_-".utf8.map { String(format: "%02x", $0) }.joined()
                    let lease = try FileHandle(forUpdating: output.appendingPathComponent(".archive-leases-v1/\(leaseName)"))
                    defer { try? lease.close() }
                    XCTAssertEqual(flock(lease.fileDescriptor, LOCK_EX | LOCK_NB), 0)
                    throw BackendError.timeout
                }
            }
            XCTFail("The stuck transfer must not complete")
        } catch BackendError.timeout {}
    }

    func testInputPreservesExtractorAliasesAndOrdinarySearch() {
        XCTAssertEqual(PreviewState.inputs(from: " :ytwatchlater \r\n\n artist - track \n"),
                       [":ytwatchlater", "artist - track"])
    }

    func testPreviewInputLimitsRejectOversizedPasteWithoutTruncating() async throws {
        XCTAssertNil(PreviewState.inputIssue(Array(repeating: "https://example.test/playlist", count: 100)))
        XCTAssertEqual(PreviewState.inputIssue(["a", "b"], limit: 1), .tooMany(1))
        XCTAssertEqual(PreviewState.inputIssue([String(repeating: "x", count: 65_537)]), .tooLarge)
        XCTAssertEqual(PreviewState.inputIssue(Array(repeating: String(repeating: "x", count: 45_000), count: 3)), .tooLarge)
        let service = PreviewService(configuration: WorkerConfiguration(executable: URL(fileURLWithPath: "/fixture/no-worker")))
        do {
            _ = try await service.analyse(Array(repeating: "query", count: 101))
            XCTFail("Invalid paste must fail before worker launch")
        } catch let issue as PreviewState.InputIssue {
            XCTAssertEqual(issue, .tooMany(100))
        }
    }

    func testDispatchRejectsNoSelectionMultipleSelectionAndStalePreviewBeforeJournaling() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = TransferJournal(directory: root.appendingPathComponent("journal"))
        let request = UUID(), first = UUID(), second = UUID()
        func build(_ id: UUID) throws -> PreviewState {
            var state = PreviewState()
            state.begin(id)
            try state.accept(item(id, source: first, origin: "https://example.test/first"))
            try state.accept(item(id, source: second, origin: "https://example.test/second"))
            try state.accept(completion(id, count: 2))
            return state
        }
        let multiple = try build(request)
        var absent = multiple
        absent.select([])
        var stale = try build(UUID())
        stale.select([first])
        let preview = ReviewedPreview(state: multiple, requestID: request)
        let owner = BackendClient()
        for selection in [multiple, absent, stale] {
            do {
                _ = try await ReviewedTransfer.one(selection: selection, sourceID: first, preview: preview,
                                                   owner: owner, parent: root, journal: journal)
                XCTFail("Invalid consent should be rejected")
            } catch BackendError.malformedFrame {
                // Must reject before any journal write or attempt to use the idle worker.
            }
        }
        let records = try await journal.recover()
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testCompletionFromAnOldRequestDoesNotFinishTheCurrentPreview() throws {
        var preview = PreviewState()
        let current = UUID()
        preview.begin(current)
        preview.accept(try completion(UUID(), count: 0))
        XCTAssertEqual(preview.stage, .analysing)
        preview.accept(try completion(current, count: 0))
        XCTAssertEqual(preview.stage, .ready)
        XCTAssertNil(preview.requestID)
        XCTAssertTrue(preview.tableRows.isEmpty)
    }

    func testCompletionCannotPublishAnIncompleteResultSet() throws {
        var preview = PreviewState()
        let id = UUID()
        preview.begin(id)
        preview.accept(try completion(id, count: 1))
        XCTAssertEqual(preview.stage, .failed)
        XCTAssertTrue(preview.selected.isEmpty)
    }

    func testCapacityFailureDiscardsPartialPreviewAndRetainsOnlySafeCode() throws {
        let request = UUID(), source = UUID()
        var state = PreviewState()
        state.begin(request)
        state.accept(try item(request, source: source, origin: "https://example.test/partial"))
        let event = try BackendMessage.decode(JSONSerialization.data(withJSONObject: [
            "protocol_version": ProtocolContract.version, "kind": "event", "type": "analysis.failed",
            "request_id": request.uuidString, "session_id": UUID().uuidString,
            "job_id": NSNull(), "source_id": NSNull(), "timestamp": "2026-01-01T00:00:00Z", "sequence": 3,
            "payload": ["error": ["code": "analysis.capacity", "category": "extraction", "stage": "analysis",
                                  "safe_message": "Fixture", "retryable": false, "retry_options": [String]()]]
        ]))
        state.accept(event)
        XCTAssertEqual(state.stage, .failed)
        XCTAssertEqual(state.failure, .operationFailed("analysis.capacity"))
        XCTAssertTrue(state.tableRows.isEmpty)
        XCTAssertTrue(state.selected.isEmpty)
        XCTAssertNil(state.completedRequestID)
    }

    func testPreviewCannotAccumulateMoreThanAdvertisedRows() throws {
        let request = UUID()
        var state = PreviewState()
        state.begin(request, maximumRows: 1)
        let initial = try item(request, source: UUID(), origin: "https://example.test/one")
        state.accept(initial)
        state.accept(initial)
        XCTAssertEqual(state.stage, .analysing, "Duplicate source IDs do not consume an additional row")
        state.accept(try item(request, source: UUID(), origin: "https://example.test/two"))
        state.accept(try completion(request, count: 2))
        XCTAssertEqual(state.stage, .failed)
        XCTAssertEqual(state.failure, .operationFailed("analysis.capacity"))
        XCTAssertTrue(state.tableRows.isEmpty)
        XCTAssertTrue(state.selected.isEmpty)
    }

    func testSpotifyCandidatesRequireExplicitSelectionEvenInMixedBatches() throws {
        var preview = PreviewState()
        let request = UUID(), plain = UUID(), scored = UUID(), unscored = UUID()
        preview.begin(request)
        try preview.accept(item(request, source: plain, origin: "https://example.test/one"))
        try preview.accept(item(request, source: scored, origin: "https://open.spotify.com/track/one", confidence: 97))
        try preview.accept(item(request, source: unscored, origin: "https://open.spotify.com/track/two"))
        try preview.accept(completion(request, count: 3))
        XCTAssertTrue(preview.requiresMatchReview)
        XCTAssertEqual(preview.selected, [plain])
        preview.select([])
        preview.selectAll()
        XCTAssertEqual(preview.selected, [plain])
        preview.select([unscored])
        preview.selectAll()
        XCTAssertEqual(preview.selected, [plain, unscored])
    }

    func testLargePreviewRetainsTableOrderAndOnlySelectsNonMatchesInBulk() throws {
        let request = UUID()
        let ids = (0..<5_000).map { _ in UUID() }
        var state = PreviewState()
        state.begin(request)
        for (offset, source) in ids.enumerated() {
            let origin = offset.isMultiple(of: 5) ? "https://open.spotify.com/track/test" : "https://example.test/media"
            state.accept(try item(request, source: source, origin: origin))
        }
        XCTAssertTrue(state.tableRows.isEmpty)
        XCTAssertEqual(state.discoveredCount, 5_000)
        XCTAssertTrue(state.selected.isEmpty)
        state.accept(try completion(request, count: ids.count))
        XCTAssertEqual(state.discoveredCount, 0)
        XCTAssertTrue(state.requiresMatchReview)
        XCTAssertEqual(state.tableRows.map(\.id), ids)
        XCTAssertEqual(state.selected.count, 4_000)
        XCTAssertEqual(state.tableRows.first?.matchLabel, "Unscored")
        XCTAssertEqual(state.item(withID: ids[1])?.sourceID, ids[1])
        state.select([ids[0]])
        state.selectAll()
        XCTAssertEqual(state.selected.count, 4_001)
        XCTAssertTrue(state.selected.contains(ids[0]))
        XCTAssertFalse(state.selected.contains(ids[5]))
    }

    func testFilteredSelectionPreservesHiddenChoicesAndRejectsInjectedIDs() throws {
        let request = UUID(), first = UUID(), second = UUID(), match = UUID()
        var state = PreviewState()
        state.begin(request)
        state.accept(try item(request, source: first, origin: "https://example.test/a", title: "Alpha"))
        state.accept(try item(request, source: second, origin: "https://example.test/b", title: "Bravo"))
        state.accept(try item(request, source: match, origin: "https://open.spotify.com/track/example", title: "Bravo match"))
        state.accept(try completion(request, count: 3))
        let visible = Set(state.matchingRows(" bravo ").map(\.id))
        XCTAssertEqual(visible, [second, match])
        XCTAssertEqual(state.hiddenSelectionCount(visible: visible), 1)
        state.selectVisible([match, UUID()], visible: visible)
        XCTAssertEqual(state.selected, [first, match])
        state.selectVisible([], visible: visible)
        XCTAssertEqual(state.selected, [first])
        XCTAssertEqual(state.matchingRows("youtube").map(\.id), [first, second, match])
        state.select([first, second])
        state.keepOnlyVisibleSelection(visible.union([UUID()]))
        XCTAssertEqual(state.selected, [second])
        state.addDefaultSelection(on: [match, UUID()])
        XCTAssertEqual(state.selected, [second], "Page controls must not auto-select an unreviewed match")
        XCTAssertEqual(state.hiddenSelectionCount(visible: visible), 0)
    }

    func testLargeBackgroundPreviewSearchPreservesOrderAndHiddenSelection() async throws {
        let request = UUID()
        let ids = (0..<5_000).map { _ in UUID() }
        var state = PreviewState()
        state.begin(request)
        for (index, id) in ids.enumerated() {
            let title = index.isMultiple(of: 2) ? "Included \(index)" : "Other \(index)"
            state.accept(try item(request, source: id, origin: "https://example.test/media", title: title))
        }
        state.accept(try completion(request, count: ids.count))
        let rows = state.tableRows
        let result = try await PreviewState.search(rows, query: " INCLUDED ")
        let expected = ids.enumerated().filter { $0.offset.isMultiple(of: 2) }.map { $0.element }
        XCTAssertEqual(result.rows.map(\.id), expected)
        XCTAssertEqual(result.ids, Set(expected))
        XCTAssertEqual(PreviewRow.pageCount(for: rows.count), 25)
        XCTAssertEqual(PreviewRow.pageCount(for: result.rows.count), 13)
        XCTAssertEqual(PreviewRow.page(12, of: result.rows).count, 100)
        let pageIDs = Set(PreviewRow.page(0, of: rows).map(\.id))
        state.selectVisible([], visible: pageIDs)
        XCTAssertEqual(state.selected.count, 4_800)
        XCTAssertTrue(state.selected.contains(ids.last!))
        state.addDefaultSelection(on: pageIDs.union([UUID()]))
        XCTAssertEqual(state.selected.count, 5_000)
        state.selectVisible([ids[0], UUID()], visible: result.ids)
        XCTAssertEqual(state.selected.count, 2_501)
        XCTAssertTrue(state.selected.contains(ids[1]))
        XCTAssertFalse(state.selected.contains(ids[2]))

        let obsolete = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PreviewState.search(rows, query: "other")
        }
        do {
            _ = try await obsolete.value
            XCTFail("A cancelled preview search returned results")
        } catch is CancellationError {}
    }

    private func item(_ id: UUID, source: UUID, origin: String, confidence: Double? = nil,
                      title: String = "Synthetic match") throws -> BackendMessage {
        let fields: [String: Any] = [
            "source_id": source.uuidString, "title": title, "uploader": "",
            "display_url": "https://youtube.test/watch", "original_display_url": origin,
            "source": "Youtube", "collection_title": "", "collection_type": "",
            "confidence": confidence.map { $0 as Any } ?? NSNull(),
            "available_subtitles": [], "automatic_captions": []
        ]
        return try BackendMessage.decode(JSONSerialization.data(withJSONObject: [
            "protocol_version": ProtocolContract.version, "kind": "event", "type": "analysis.item",
            "request_id": id.uuidString, "session_id": UUID().uuidString,
            "job_id": NSNull(), "source_id": source.uuidString,
            "timestamp": "2026-01-01T00:00:00Z", "sequence": 2,
            "payload": ["item": fields]
        ]))
    }

    private func completion(_ id: UUID, count: Int, authentication: String = "None") throws -> BackendMessage {
        try BackendMessage.decode(JSONSerialization.data(withJSONObject: [
            "protocol_version": ProtocolContract.version, "kind": "event", "type": "analysis.completed",
            "request_id": id.uuidString, "session_id": UUID().uuidString,
            "job_id": NSNull(), "source_id": NSNull(),
            "timestamp": "2026-01-01T00:00:00Z", "sequence": 2,
            "payload": ["count": count, "effective_authentication": authentication]
        ]))
    }

    func testAnalysisInactivityDeadlineRenewsOnlyWhileTheWorkerFindsNewItems() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        for pacing in ["progress", "stall"] {
            var environment = ProcessInfo.processInfo.environment
            environment["PYTHONPATH"] = root.appendingPathComponent("src").path
            environment["MEDIAGRABBER_FIXTURE_ANALYSIS_PACING"] = pacing
            let service = PreviewService(configuration: WorkerConfiguration(executable: URL(fileURLWithPath: python),
                arguments: [root.appendingPathComponent("tests/backend_subprocess_fixture.py").path],
                workingDirectory: root, environment: environment))
                .using(.init(mode: "Direct"), authentication: .init(allowBrowserSession: true))
            do {
                let result = try await service.withReviewedPreview(Array(repeating: ":ytwatchlater", count: 4),
                    inactivityNanoseconds: 2_500_000_000) { preview, _ in preview.state }
                XCTAssertEqual(pacing, "progress")
                XCTAssertEqual(result.stage, .ready)
                XCTAssertEqual(result.tableRows.count, 4)
            } catch BackendError.timeout {
                XCTAssertEqual(pacing, "stall")
            }
        }
    }

    func testWorkspaceAnalysisUsesActualWorkerWithSyntheticExtractor() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        let service = PreviewService(configuration: WorkerConfiguration(
            executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_subprocess_fixture.py").path],
            workingDirectory: root, environment: environment
        )).using(.init(mode: "Direct"), authentication: .init(allowBrowserSession: true))
        let discovery = expectation(description: "Worker discovered a result before review")
        let (state, owner) = try await service.withReviewedPreview([":ytwatchlater"], discovered: { count in
            XCTAssertEqual(count, 1)
            discovery.fulfill()
        }) { preview, client in
            XCTAssertEqual(preview.state.stage, .ready)
            let lifecycle = await client.lifecycle()
            XCTAssertEqual(lifecycle, .ready)
            let pong = try await client.send(.ping)
            XCTAssertEqual(pong.type, "session.ping")
            return (preview.state, client)
        }
        await fulfillment(of: [discovery], timeout: 1)
        let closed = await owner.lifecycle()
        XCTAssertEqual(closed, .stopped)
        var result = state
        XCTAssertEqual(result.stage, .ready)
        XCTAssertEqual(result.reviewAccess, .browserSession)
        let item = try XCTUnwrap(result.tableRows.first?.item)
        XCTAssertEqual(item.displayURL, "https://youtube.test/watch")
        XCTAssertEqual(result.selected, [item.sourceID])
        result.select([UUID()])
        XCTAssertTrue(result.selected.isEmpty)
        result.selectAll()
        XCTAssertEqual(result.selected, [item.sourceID])
    }
}
