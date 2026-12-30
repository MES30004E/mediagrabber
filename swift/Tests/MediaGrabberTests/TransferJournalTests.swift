import Foundation
import XCTest
@testable import MediaGrabber

final class TransferJournalTests: XCTestCase {
    func testReviewAgainBuildsOnlyRecognizedVideoLinksFromInterruptedAttempts() {
        let recognized = [
            ("v1:youtube:aBcDeFg-_12", "https://www.youtube.com/watch?v=aBcDeFg-_12"),
            ("v1:vimeo:123456789", "https://vimeo.com/123456789"),
            ("v1:dailymotion:xAbC123", "https://www.dailymotion.com/video/xAbC123")
        ]
        for (key, link) in recognized {
            var attempt = TransferJournal.Record(id: UUID(), directory: "/fixture", started: .distantPast,
                                                  mediaIdentity: key, state: .interrupted, files: [])
            XCTAssertEqual(attempt.reviewAgainURL?.absoluteString, link)
            attempt.state = .pending
            XCTAssertNil(attempt.reviewAgainURL)
            attempt.state = .completed
            XCTAssertNil(attempt.reviewAgainURL)
        }
    }

    func testReviewAgainNeverBuildsAnAddressFromPrivateOrUntrustedText() {
        let keys: [String?] = [nil, "https://example.test/token", "v1:dailymotion:kPrivateID",
                              "v1:youtube:aBcDeFg-_12?list=WL", "v1:vimeo:12345/private",
                              "v1:generic:aBcDeFg-_12"]
        for key in keys {
            let attempt = TransferJournal.Record(id: UUID(), directory: "/fixture", started: .distantPast,
                mediaIdentity: key, state: .interrupted, files: [], reviewedTitle: "https://example.test/private?token=fixture")
            XCTAssertNil(attempt.reviewAgainURL)
        }
    }

    func testMissingFileReviewRequiresBothCompletedAttemptAndMissingEvidence() {
        var record = TransferJournal.Record(id: UUID(), directory: "/fixture", started: .distantPast,
            mediaIdentity: "v1:vimeo:123456", state: .completed, files: ["/fixture/movie.mp4"])
        XCTAssertEqual(record.missingFileReviewURL(evidence: .missing)?.absoluteString, "https://vimeo.com/123456")
        for evidence in [nil, .unavailable, .unverified, .verified] as [TransferDestination.ArchiveEvidence?] {
            XCTAssertNil(record.missingFileReviewURL(evidence: evidence))
        }
        record.state = .pending
        XCTAssertNil(record.missingFileReviewURL(evidence: .missing))
        record.state = .interrupted
        XCTAssertNil(record.missingFileReviewURL(evidence: .missing))
        record.state = .completed
        record.mediaIdentity = "v1:dailymotion:kPrivateID"
        XCTAssertNil(record.missingFileReviewURL(evidence: .missing))
    }

    func testHistoryRefreshFollowsAttemptWhenNewerResultsShiftItsPage() {
        let records = (0..<240).map { index in
            TransferJournal.Record(id: UUID(), directory: "/fixture/\(index)", started: .distantPast,
                                   state: .interrupted, files: [])
        }
        // The previous snapshot began at the last 40 rows; 200 arrivals
        // place the selected attempt on the next page.
        let visibleBeforeRefresh = records[215].id
        let restored = TransferJournal.Record.restoredPosition(page: 0, selection: visibleBeforeRefresh, in: records)
        XCTAssertEqual(restored.page, 1)
        XCTAssertEqual(restored.selection, visibleBeforeRefresh)
        let unselected = TransferJournal.Record.restoredPosition(page: 1, selection: nil, in: records)
        XCTAssertEqual(unselected.page, 1)
        XCTAssertNil(unselected.selection)
    }

    func testHistoryRefreshClampsRemovedPageAndClearsMissingSelection() {
        let record = TransferJournal.Record(id: UUID(), directory: "/fixture/retained", started: .distantPast,
                                            state: .interrupted, files: [])
        let removed = UUID()
        let restored = TransferJournal.Record.restoredPosition(page: 4, selection: removed, in: [record])
        XCTAssertEqual(restored.page, 0)
        XCTAssertNil(restored.selection)
        let empty = TransferJournal.Record.restoredPosition(page: 4, selection: removed, in: [])
        XCTAssertEqual(empty.page, 0)
        XCTAssertNil(empty.selection)
    }

    func testCheckingMoreKeepsTheFullBatchAndOnlyProbesUnfinishedItems() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = TransferJournal(directory: root.appendingPathComponent("journal"))
        let volume = UUID()
        let available: @Sendable (URL) -> UUID? = { _ in volume }
        let keys = (0..<33).map { "v1:youtube:\(String(format: "%011d", $0))" }
        var lastFolder: URL?
        for key in keys {
            let target = try TransferDestination.reserve(in: root, volumeAt: available)
            let file = target.directory.appendingPathComponent("fixture.mp4")
            try Data([1, 2, 3]).write(to: file)
            let id = try await journal.begin(destination: target, mediaIdentity: key)
            let evidence = try XCTUnwrap(target.captureEvidence(for: [file.path]))
            try await journal.complete(id, files: [file.path], fileEvidence: evidence)
            lastFolder = target.directory
        }
        let rows: [String?] = keys.map(Optional.some) + [keys[0], "v1:youtube:abcdefghijk", nil]
        let first = try await journal.reviewBatch(rows, volumeAt: available)
        XCTAssertEqual(first.existing, 32)
        XCTAssertEqual(first.deferred, 1)
        XCTAssertEqual(first.uncertain, 0)
        XCTAssertEqual(Array(first.decisions.suffix(4)), [.deferred, .repeated, .ready, .ready])

        let allowedFolder = try XCTUnwrap(lastFolder).path
        let next = try await journal.reviewBatch(rows, continuing: first, volumeAt: { url in
            XCTAssertEqual(url.path, allowedFolder, "Do not probe previously reviewed locations again")
            return volume
        })
        XCTAssertEqual(next.existing, 33)
        XCTAssertEqual(next.deferred, 0)
        XCTAssertEqual(next.readyCount, 2)
        XCTAssertEqual(Array(next.decisions.suffix(4)), [.existing, .repeated, .ready, .ready])
        XCTAssertEqual(next.labels.count, rows.count)
        let retried = try await journal.reviewBatch([keys.last], volumeAt: available)
        XCTAssertEqual(retried.decisions, [.existing])
        let stored = try await journal.recover()
        XCTAssertEqual(stored.count, keys.count)
    }

    func testBatchReviewContinuationDoesNotReuseDecisionsForChangedSelection() throws {
        let first = "v1:youtube:AAAAAAAAAAA", second = "v1:youtube:BBBBBBBBBBB"
        let previous = try ArchiveBatchReview.evaluate([first, second], active: []) { key in
            key == first ? .existing : nil
        }
        let updated = try ArchiveBatchReview.evaluate([second, first], active: [], continuing: previous) { key in
            key == first ? .missing : .storageUnavailable
        }
        XCTAssertEqual(updated.decisions, [.held, .ready])
        XCTAssertEqual(updated.missing, 1)
        XCTAssertEqual(updated.existing, 0)
    }

    func testFreshActiveTransferOverridesEarlierReadyReview() throws {
        let first = "v1:youtube:AAAAAAAAAAA", second = "v1:youtube:BBBBBBBBBBB"
        let previous = try ArchiveBatchReview.evaluate([first, second], active: []) { key in
            key == first ? .missing : nil
        }
        let updated = try ArchiveBatchReview.evaluate([first, second], active: [first], continuing: previous) { key in
            XCTAssertEqual(key, second)
            return .existing
        }
        XCTAssertEqual(updated.decisions, [.held, .existing])
        XCTAssertEqual(updated.active, 1)
        XCTAssertEqual(updated.readyCount, 0)
    }

    func testAttemptOrdinalsUseOnlyStableIdentityAndKeepEveryAttempt() throws {
        let identity = "v1:youtube:abcdefghijk"
        let first = TransferJournal.Record(id: UUID(), directory: "/fixture/1", started: .distantPast,
            mediaIdentity: identity, state: .interrupted, files: [], reviewedTitle: "A different title")
        let second = TransferJournal.Record(id: UUID(), directory: "/fixture/2", started: .distantFuture,
            mediaIdentity: identity, state: .completed, files: ["/fixture/2/file.mp4"], reviewedTitle: "Title")
        let unrelated = TransferJournal.Record(id: UUID(), directory: "/fixture/3", started: .distantFuture,
            state: .completed, files: ["/fixture/3/file.mp4"], reviewedTitle: "Title")
        let records = [unrelated, second, first]
        XCTAssertEqual(try TransferJournal.Record.attemptOrdinals(records), [second.id: 2])
        XCTAssertEqual(records.count, 3)
    }

    func testHistorySeparatesConfirmedFailuresFromInterruptedAttempts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("journal")
        let journal = TransferJournal(directory: path)
        let failureDestination = try TransferDestination.reserve(in: root)
        let failed = try await journal.begin(destination: failureDestination, mediaIdentity: "v1:youtube:aBcDeFg-_12")
        let unfinished = try await journal.begin(destination: TransferDestination.reserve(in: root))
        let partial = failureDestination.directory.appendingPathComponent("partial.part")
        try Data([1]).write(to: partial)
        try await journal.fail(failed, kind: .authentication)
        await journal.stopTracking(unfinished)

        let records = try await TransferJournal(directory: path).recover()
        XCTAssertEqual(records.first(where: { $0.id == failed })?.reviewAgainURL?.absoluteString,
                       "https://www.youtube.com/watch?v=aBcDeFg-_12")
        let failures = try TransferJournal.Record.search(records, query: "sign-in required", state: .interrupted, failed: true)
        XCTAssertEqual(failures.map(\.id), [failed])
        XCTAssertFalse(try XCTUnwrap(failures.first).canRelink)
        XCTAssertEqual(try TransferJournal.Record.search(records, query: "", state: .interrupted, failed: false).map(\.id), [unfinished])
        XCTAssertEqual(try Data(contentsOf: partial), Data([1]))
    }

    func testLargeHistorySearchMatchesExistingFilterAndHonorsCancellation() async throws {
        let records: [TransferJournal.Record] = (0..<5_000).map { index in
            .init(id: UUID(), directory: "/fixture/\(index)", started: .distantPast,
                  state: index.isMultiple(of: 2) ? .completed : .interrupted, files: [],
                  reviewedTitle: index.isMultiple(of: 10) ? "Selected recording" : "Another item")
        }
        let matched = try TransferJournal.Record.search(records, query: " recording ", state: .completed)
        XCTAssertEqual(matched.count, 500)
        XCTAssertEqual(matched, TransferJournal.Record.matching(records, query: "recording", state: .completed))
        XCTAssertEqual(TransferJournal.Record.pageCount(for: records.count), 25)
        XCTAssertEqual(TransferJournal.Record.page(24, of: records).last?.id, records.last?.id)
        XCTAssertEqual(TransferJournal.Record.pageCount(for: matched.count), 3)
        XCTAssertEqual(TransferJournal.Record.page(2, of: matched).count, 100)
        XCTAssertTrue(TransferJournal.Record.page(3, of: matched).isEmpty)
        let stopped = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try TransferJournal.Record.search(records, query: "recording")
        }
        do {
            _ = try await stopped.value
            XCTFail("Cancelled History search must not publish results")
        } catch is CancellationError {}
    }

    func testStartingNewBatchPreservesAbandonedReceiptAsPreviousWithoutReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var old: TransferJournal? = TransferJournal(directory: root)
        let oldID = try await old!.beginBatchReceipt(selectedCount: 3, result: .init(held: 1))
        old = nil
        let current = TransferJournal(directory: root)
        let newID = try await current.beginBatchReceipt(selectedCount: 2)
        let latest = try await current.latestBatchReceipt()
        let previous = try await current.previousBatchReceipt(excluding: latest?.id)
        XCTAssertEqual(latest?.id, newID)
        XCTAssertEqual(latest?.state, .running)
        XCTAssertEqual(previous?.id, oldID)
        XCTAssertEqual(previous?.state, .interrupted)
        XCTAssertEqual(previous?.interruption, .appClosed)
        XCTAssertEqual(previous?.result.held, 1)
    }

    func testSavedBatchHistoryKeepsLegacyPreviousAndAbandonedOutcomesAfterRotation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = BatchReceipt(id: UUID(), started: .distantPast, selectedCount: 2,
                                  state: .finished, result: .init(completed: 2))
        try JSONEncoder().encode(legacy).write(to: root.appendingPathComponent("PreviousBatchReceipt-v1.json"))
        var prior: TransferJournal? = TransferJournal(directory: root)
        let abandoned = try await prior!.beginBatchReceipt(selectedCount: 3, result: .init(completed: 1))
        let destination = root.appendingPathComponent("fixture-output", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let preparation = try await prior!.prepare(in: destination, mediaIdentity: "v1:vimeo:123456", force: false,
                                                   batchID: abandoned)
        guard case .reserved(_, _, let attempt) = preparation else {
            return XCTFail("The fixture transfer must reserve a new output folder")
        }
        try await prior!.fail(attempt, kind: .download)
        prior = nil

        let current = TransferJournal(directory: root)
        let middle = try await current.beginBatchReceipt(selectedCount: 2)
        try await current.updateBatchReceipt(middle, result: .init(completed: 2), state: .finished)
        let latest = try await current.beginBatchReceipt(selectedCount: 2)
        let reopened = TransferJournal(directory: root)
        let snapshot = try await reopened.savedBatchReceipts()
        withExtendedLifetime(current) {}
        XCTAssertEqual(snapshot.receipts.map(\.id), [latest, middle, abandoned, legacy.id])
        XCTAssertEqual(snapshot.receipts.map(\.state), [.running, .finished, .interrupted, .finished])
        XCTAssertEqual(snapshot.receipts.first { $0.id == abandoned }?.interruption, .appClosed)
        XCTAssertEqual(snapshot.receipts.first { $0.id == abandoned }?.result.completed, 1)
        XCTAssertEqual(snapshot.unreadableCount, 0)
        let receipt = try XCTUnwrap(snapshot.receipts.first { $0.id == abandoned })
        let attempts = try await reopened.historySnapshot()
        let recovery = try TransferJournal.Record.batchFreshReview(attempts.records, receipt: receipt)
        XCTAssertEqual(recovery?.links, ["https://vimeo.com/123456"])
    }

    func testUnreadableArchivedReceiptDoesNotHideValidBatches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = TransferJournal(directory: root)
        let prior = try await journal.beginBatchReceipt(selectedCount: 2)
        try await journal.updateBatchReceipt(prior, result: .init(completed: 2), state: .finished)
        let latest = try await journal.beginBatchReceipt(selectedCount: 2)
        let invalid = root.appendingPathComponent("BatchReceipt-v1-\(UUID().uuidString).json")
        try Data([0xFF]).write(to: invalid)

        let snapshot = try await journal.savedBatchReceipts()
        XCTAssertEqual(snapshot.receipts.map(\.id), [latest, prior])
        XCTAssertEqual(snapshot.unreadableCount, 1)
        XCTAssertEqual(try Data(contentsOf: invalid), Data([0xFF]))
    }

    func testRotationLeavesLatestIntactWhenAnArchiveCopyConflicts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = TransferJournal(directory: root)
        let latest = try await journal.beginBatchReceipt(selectedCount: 2)
        try await journal.updateBatchReceipt(latest, result: .init(completed: 2), state: .finished)
        let current = try await journal.latestBatchReceipt()
        var conflicting = try XCTUnwrap(current)
        conflicting.result = .init(failed: 2)
        let archive = root.appendingPathComponent("BatchReceipt-v1-\(latest.uuidString).json")
        let bytes = try JSONEncoder().encode(conflicting)
        try bytes.write(to: archive)

        do {
            _ = try await journal.beginBatchReceipt(selectedCount: 3)
            XCTFail("Rotation must not choose between conflicting terminal receipts")
        } catch TransferJournal.Failure.invalidRecord {}
        let after = try await journal.latestBatchReceipt()
        XCTAssertEqual(after?.id, latest)
        XCTAssertEqual(after?.result.completed, 2)
        XCTAssertEqual(try Data(contentsOf: archive), bytes)
    }

    func testSavedBatchChoicesArePagedWithoutDroppingOlderReceipts() {
        let fixtures = (0..<42).map { index in
            BatchReceipt(id: UUID(), started: Date(timeIntervalSince1970: Double(100 - index)), selectedCount: 2)
        }
        let snapshot = TransferJournal.SavedBatchReceipts(receipts: fixtures)
        XCTAssertEqual(snapshot.choicePage(0).count, 20)
        XCTAssertEqual(snapshot.choicePage(1).first, 20)
        XCTAssertEqual(Array(snapshot.choicePage(2)), [40, 41])
        XCTAssertTrue(snapshot.choicePage(3).isEmpty)
    }

    func testHistoryScopesOnlyExplicitBatchAttemptsAndReadsLegacyRows() throws {
        let first = UUID()
        let second = UUID()
        var legacy = TransferJournal.Record(id: UUID(), directory: "/example", started: Date(),
                                            state: .completed, files: [], reviewedTitle: "Example")
        let data = try JSONEncoder().encode(legacy)
        legacy = try JSONDecoder().decode(TransferJournal.Record.self, from: data)
        XCTAssertNil(legacy.batchID)
        let completed = TransferJournal.Record(id: UUID(), directory: "/example", started: Date(),
            state: .completed, files: [], reviewedTitle: "Example", batchID: first)
        let failed = TransferJournal.Record(id: UUID(), directory: "/example", started: Date(),
            state: .interrupted, files: [], reviewedTitle: "Example", batchID: first, failureKind: .download)
        let other = TransferJournal.Record(id: UUID(), directory: "/example", started: Date(),
            state: .completed, files: [], reviewedTitle: "Example", batchID: second)
        let records = [legacy, completed, failed, other]
        XCTAssertEqual(try TransferJournal.Record.search(records, query: "example"), records)
        XCTAssertEqual(try TransferJournal.Record.search(records, query: "example", batchID: first), [completed, failed])
        XCTAssertEqual(try TransferJournal.Record.search(records, query: "example", state: .interrupted,
                                                         failed: true, batchID: first), [failed])
        XCTAssertEqual(try TransferJournal.Record.search(records, query: "", batchID: second), [other])
        XCTAssertTrue(try TransferJournal.Record.search(records, query: "absent", batchID: first).isEmpty)
    }

    func testHistoryShowsUnavailableStorageSeparatelyFromMissingFiles() {
        XCTAssertEqual(TransferHistoryWorkspace.statusLabel(for: .unavailable), "Storage unavailable")
        XCTAssertEqual(TransferHistoryWorkspace.statusLabel(for: .missing), "Completed — file missing")
        XCTAssertEqual(TransferHistoryWorkspace.statusLabel(for: .verified), "Completed — verified")
        XCTAssertEqual(TransferHistoryWorkspace.statusLabel(for: .unverified), "Completed — unverified")
    }

    func testBatchReviewFromHistoryOnlyUsesRecordedInterruptedAttemptsInThatReceipt() throws {
        let batch = UUID(), other = UUID()
        let start = Date(timeIntervalSince1970: 100)
        func record(_ offset: TimeInterval, _ identity: String?, _ state: TransferJournal.Record.State,
                    _ group: UUID?) -> TransferJournal.Record {
            .init(id: UUID(), directory: "/fixture", started: start.addingTimeInterval(offset),
                mediaIdentity: identity, state: state, files: [], batchID: group)
        }
        let records = [
            record(7, "v1:youtube:ZZZZZZZZZZZ", .interrupted, nil),
            record(6, "v1:youtube:YYYYYYYYYYY", .interrupted, other),
            record(5, "v1:dailymotion:kPrivateID", .interrupted, batch),
            record(4, "v1:youtube:aBcDeFg-_12", .interrupted, batch),
            record(3, "v1:youtube:XXXXXXXXXXX", .pending, batch),
            record(2, "v1:youtube:WWWWWWWWWWW", .completed, batch),
            record(1, "v1:vimeo:987654", .interrupted, batch),
            record(0, "v1:youtube:aBcDeFg-_12", .interrupted, batch),
        ]
        let receipt = BatchReceipt(id: batch, started: start, selectedCount: 6, state: .interrupted)
        let review = try XCTUnwrap(TransferJournal.Record.batchFreshReview(records, receipt: receipt))
        XCTAssertEqual(review.links, ["https://www.youtube.com/watch?v=aBcDeFg-_12", "https://vimeo.com/987654"])
        XCTAssertEqual(review.duplicateLinkCount, 1)
        XCTAssertEqual(review.missingLinkCount, 1)
    }

    func testInterruptedBatchPlanRecoversUnattemptedItemsAfterRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let planned = ["v1:vimeo:111", "v1:vimeo:222", nil, "v1:dailymotion:kPrivateID", "v1:vimeo:333"]
        var owner: TransferJournal? = TransferJournal(directory: root)
        let id = try await owner!.beginBatchReceipt(selectedCount: 6, result: .init(held: 1), planned: planned)
        let prepared = try await owner!.prepare(in: output, mediaIdentity: "v1:vimeo:111", force: false, batchID: id)
        guard case .reserved(_, _, let attempt) = prepared else { return XCTFail("The fixture item must be reserved") }
        try await owner!.fail(attempt, kind: .download)
        owner = nil

        let reopened = TransferJournal(directory: root)
        let latest = try await reopened.latestBatchReceipt()
        let receipt = try XCTUnwrap(latest)
        XCTAssertEqual(receipt.state, .interrupted)
        let plan = try await reopened.batchPlan(for: id)
        let records = try await reopened.recover()
        let review = try XCTUnwrap(TransferJournal.Record.batchFreshReview(records, receipt: receipt, plan: plan))
        XCTAssertEqual(review.links, ["https://vimeo.com/111", "https://vimeo.com/222", "https://vimeo.com/333"])
        XCTAssertEqual(review.missingLinkCount, 2)
        XCTAssertEqual(review.duplicateLinkCount, 0)

        let otherPlan = BatchPlan(id: UUID(), identities: ["v1:vimeo:444"])
        let unrelated = try TransferJournal.Record.batchFreshReview(records, receipt: receipt, plan: otherPlan)
        XCTAssertEqual(unrelated?.links, ["https://vimeo.com/111"])
    }

    func testBatchPlanKeepsOnlyIdentitiesAndIsRemovedWhenTheBatchFinishes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = TransferJournal(directory: root)
        let stopped = try await journal.beginBatchReceipt(selectedCount: 2,
            planned: ["https://example.test/video?token=fixture", "v1:vimeo:222"])
        try await journal.updateBatchReceipt(stopped, result: .init(), state: .interrupted, interruption: .stopped)
        let kept = try await journal.batchPlan(for: stopped)
        XCTAssertEqual(kept?.identities, [nil, "v1:vimeo:222"])

        let finished = try await journal.beginBatchReceipt(selectedCount: 2, planned: ["v1:vimeo:333", "v1:vimeo:444"])
        try await journal.updateBatchReceipt(finished, result: .init(completed: 2), state: .finished)
        let removed = try await journal.batchPlan(for: finished)
        XCTAssertNil(removed)
        let stillKept = try await journal.batchPlan(for: stopped)
        XCTAssertEqual(stillKept, kept)
        let history = try await journal.historySnapshot()
        XCTAssertEqual(history.unreadableCount, 0)

        try Data([0xFF]).write(to: root.appendingPathComponent("BatchPlan-v1-\(stopped.uuidString).json"))
        do {
            _ = try await journal.batchPlan(for: stopped)
            XCTFail("A damaged plan must not look like a batch without one")
        } catch {}
    }

    func testBatchReviewFromHistoryCannotStageRunningOrUnlinkedReceipts() throws {
        let id = UUID()
        let row = TransferJournal.Record(id: UUID(), directory: "/fixture", started: .distantPast,
            mediaIdentity: "v1:vimeo:123456", state: .interrupted, files: [], batchID: id)
        var receipt = BatchReceipt(id: id, started: .distantPast, selectedCount: 2)
        XCTAssertNil(try TransferJournal.Record.batchFreshReview([row], receipt: receipt))
        receipt.state = .interrupted
        XCTAssertNil(try TransferJournal.Record.batchFreshReview([], receipt: receipt))
    }

    func testLatestBatchReceiptKeepsCountsAndProjectsAnAbandonedOwnerAsInterrupted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("journal")
        defer { try? FileManager.default.removeItem(at: root) }
        var owner: TransferJournal? = TransferJournal(directory: directory)
        let observer = TransferJournal(directory: directory)
        let empty = try await observer.latestBatchReceipt()
        XCTAssertNil(empty)
        let id = try await owner!.beginBatchReceipt(selectedCount: 3, result: .init(held: 1))
        try await owner!.updateBatchReceipt(id, result: .init(completed: 1, held: 1))
        let active = try await observer.latestBatchReceipt()
        XCTAssertEqual(active?.state, .running)
        do {
            _ = try await observer.beginBatchReceipt(selectedCount: 3)
            XCTFail("A live batch owner must retain its receipt")
        } catch TransferJournal.Failure.verifying {}
        owner = nil
        let recovered = try await observer.latestBatchReceipt()
        XCTAssertEqual(recovered?.state, .interrupted)
        XCTAssertEqual(recovered?.interruption, .appClosed)
        XCTAssertEqual(recovered?.result, .init(completed: 1, held: 1))
        XCTAssertEqual(recovered?.selectedCount, 3)
    }

    func testInterruptedReceiptPersistsSafeReasonAndLoadsPreviousSchema() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = TransferJournal(directory: root)
        let id = try await journal.beginBatchReceipt(selectedCount: 2)
        try await journal.updateBatchReceipt(id, result: .init(completed: 1), state: .interrupted, interruption: .authentication)
        let latest = try await TransferJournal(directory: root).latestBatchReceipt()
        let receipt = try XCTUnwrap(latest)
        XCTAssertEqual(receipt.interruption, .authentication)
        XCTAssertTrue(receipt.summary.contains("Sign-in is required"))
        XCTAssertTrue(receipt.summary.contains("won’t resume automatically"))

        let data = try JSONEncoder().encode(receipt)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "interruption")
        let previous = try JSONDecoder().decode(BatchReceipt.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(previous.valid)
        XCTAssertNil(previous.interruption)
        XCTAssertEqual(previous.result, receipt.result)
    }
    func testReviewedTitleIsBoundedAndNormalizesControlCharacters() {
        XCTAssertEqual(TransferJournal.titleForHistory("  Example\n\ttrack\u{0000} "), "Example track")
        XCTAssertNil(TransferJournal.titleForHistory("\n\t"))
        XCTAssertEqual(TransferJournal.titleForHistory(String(repeating: "x", count: 1_000))?.count, 512)
    }

    func testPreparingKeepsIdentityLeaseWhileCheckingStorageOffJournal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("journal")
        let journal = TransferJournal(directory: path), other = TransferJournal(directory: path)
        let key = "v1:youtube:abcdefghijk"
        let volume = UUID()
        let destination = try TransferDestination.reserve(in: root, volumeAt: { _ in volume })
        let output = destination.directory.appendingPathComponent("output.wav")
        try Data([1]).write(to: output)
        let id = try await journal.begin(destination: destination, mediaIdentity: key)
        let evidence = try XCTUnwrap(destination.captureEvidence(for: [output.path]))
        try await journal.complete(id, files: [output.path], fileEvidence: evidence)
        let entered = expectation(description: "Admission storage probe started")
        entered.assertForOverFulfill = false
        let release = DispatchSemaphore(value: 0)
        let first = Task {
            try await journal.prepare(in: root, mediaIdentity: key, force: false, volumeAt: { _ in
                entered.fulfill()
                _ = release.wait(timeout: .now() + .seconds(5))
                release.signal()
                return volume
            })
        }
        defer { release.signal(); first.cancel() }
        await fulfillment(of: [entered], timeout: 2)
        let snapshot = try await journal.historySnapshot()
        XCTAssertEqual(snapshot.records.map(\.id), [id])
        let competing = try await other.prepare(in: root, mediaIdentity: key, force: true)
        guard case .held(.active) = competing else { return XCTFail("Identity must remain claimed during verification") }
        first.cancel()
        release.signal()
        do {
            _ = try await first.value
            XCTFail("Cancellation must stop admission before making a new folder")
        } catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("MediaGrabber-") }.count, 1)
    }

    func testExplicitCheckLeavesJournalAvailableAndRejectsACompetingProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = TransferJournal(directory: root.appendingPathComponent("journal"))
        let volume = UUID()
        let destination = try TransferDestination.reserve(in: root, volumeAt: { _ in volume })
        let file = destination.directory.appendingPathComponent("output.wav")
        try Data([1]).write(to: file)
        let id = try await journal.begin(destination: destination)
        let evidence = try XCTUnwrap(destination.captureEvidence(for: [file.path]))
        try await journal.complete(id, files: [file.path], fileEvidence: evidence)

        let entered = expectation(description: "Storage probe parked off the journal")
        entered.assertForOverFulfill = false
        let allow = DispatchSemaphore(value: 0)
        let open = DispatchSemaphore(value: 0)
        let check = Task {
            try await journal.checkedCompletedFiles(id, volumeAt: { _ in
                if open.wait(timeout: .now()) == .success {
                    open.signal()
                } else {
                    entered.fulfill()
                    _ = allow.wait(timeout: .now() + .seconds(5))
                    open.signal()
                }
                return volume
            })
        }
        defer { allow.signal(); check.cancel() }
        await fulfillment(of: [entered], timeout: 2)
        let snapshot = try await journal.historySnapshot()
        XCTAssertEqual(snapshot.records.map(\.id), [id])
        do {
            _ = try await journal.checkedCompletedFiles(id, volumeAt: { _ in volume })
            XCTFail("A second explicit storage probe must not start")
        } catch TransferJournal.Failure.verifying {}
        do {
            try await journal.relink(id, to: file, volumeAt: { _ in volume })
            XCTFail("Relink must share the explicit storage probe slot")
        } catch TransferJournal.Failure.verifying {}
        check.cancel()
        allow.signal()
        do {
            _ = try await check.value
            XCTFail("Cancellation must not publish checked file paths")
        } catch is CancellationError {}
        let retried = try await journal.checkedCompletedFiles(id, volumeAt: { _ in volume })
        XCTAssertEqual(retried.verifiedURLs, [file])
    }

    func testConcurrentPreparationClaimsIdentityBeforeAnotherFolderCanBeCreated() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("journal")
        let journal = TransferJournal(directory: path)
        let other = TransferJournal(directory: path)
        let key = "v1:youtube:abcdefghijk"
        async let first = journal.prepare(in: root, mediaIdentity: key, force: false)
        async let second = other.prepare(in: root, mediaIdentity: key, force: true)
        let (firstResult, secondResult) = try await (first, second)
        let results = [firstResult, secondResult]
        let claimed = results.compactMap { result -> UUID? in
            if case .reserved(.new, _, let id) = result { return id }
            return nil
        }
        XCTAssertEqual(claimed.count, 1)
        XCTAssertEqual(results.filter { if case .held(.active) = $0 { return true }; return false }.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("MediaGrabber-") }.count, 1)
        let records = try await journal.recover()
        XCTAssertEqual(records.map(\.id), claimed)
        XCTAssertEqual(records.map(\.state), [.pending])
        let differentCase = try await other.prepare(in: root, mediaIdentity: "v1:youtube:Abcdefghijk", force: false)
        guard case .reserved(.new, _, let differentID) = differentCase else {
            return XCTFail("Case-sensitive platform IDs must not share a lock file")
        }
        await other.stopTracking(differentID)
        let id = try XCTUnwrap(claimed.first)
        await journal.stopTracking(id)
        await other.stopTracking(id)
        let retried = try await journal.prepare(in: root, mediaIdentity: key, force: false)
        guard case .reserved(.new, _, let retryID) = retried else {
            return XCTFail("An interrupted record must not retain the active lease")
        }
        XCTAssertNotEqual(id, retryID)
        await journal.stopTracking(retryID)
    }

    func testRelinkingOutputFolderKeepsOriginalEvidenceAndRequiresEveryFile() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalVolume = UUID(), newVolume = UUID()
        let store = root.appendingPathComponent("journal")
        let journal = TransferJournal(directory: store)
        let original = try TransferDestination.reserve(in: root, volumeAt: { _ in originalVolume })
        let files = ["video.mp4", "subtitles.vtt"]
        let originals = files.map { original.directory.appendingPathComponent($0) }
        let data = [Data([1, 2, 3]), Data("WEBVTT\n".utf8)]
        for (file, contents) in zip(originals, data) { try contents.write(to: file) }
        let key = "v1:youtube:abcdefghijk"
        let id = try await journal.begin(destination: original, mediaIdentity: key)
        let evidence = try XCTUnwrap(original.captureEvidence(for: originals.map(\.path)))
        try await journal.complete(id, files: originals.map(\.path), fileEvidence: evidence)
        let initial = try await journal.recover()
        let record = try XCTUnwrap(initial.first)
        let moved = root.appendingPathComponent("Moved", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: false)
        let targets = files.map { moved.appendingPathComponent($0) }
        let volumes: @Sendable (URL) -> UUID? = { $0.path == moved.path ? newVolume : originalVolume }
        try FileManager.default.moveItem(at: originals[0], to: targets[0])
        do {
            try await journal.relinkOutputFolder(record, to: moved, volumeAt: volumes)
            XCTFail("A missing sidecar must not publish a folder relink")
        } catch TransferJournal.Failure.relinkNotVerified {}
        let afterRefusal = try await journal.recover()
        XCTAssertEqual(afterRefusal, initial)
        try FileManager.default.createSymbolicLink(at: targets[1], withDestinationURL: originals[1])
        do {
            try await journal.relinkOutputFolder(record, to: moved, volumeAt: volumes)
            XCTFail("Relinking must not follow a sidecar symlink")
        } catch TransferJournal.Failure.relinkNotVerified {}
        try FileManager.default.removeItem(at: targets[1])
        try FileManager.default.moveItem(at: originals[1], to: targets[1])
        try await journal.relinkOutputFolder(record, to: moved, volumeAt: volumes)
        let reopened = TransferJournal(directory: store)
        let recovered = try await reopened.recover()
        XCTAssertEqual(recovered.first?.files, record.files)
        XCTAssertEqual(recovered.first?.fileEvidence, record.fileEvidence)
        let checked = try await reopened.checkedCompletedFiles(id, volumeAt: volumes)
        XCTAssertEqual(checked.verifiedURLs, targets)
        let admission = try await reopened.admission(for: key, force: false, volumeAt: volumes)
        XCTAssertEqual(admission, .existing)
        let offline = try await reopened.admission(for: key, force: false,
            volumeAt: { $0.path == moved.path ? nil : originalVolume })
        XCTAssertEqual(offline, .storageUnavailable)
        do {
            try await reopened.relinkOutputFolder(record, to: moved, volumeAt: volumes)
            XCTFail("A stale folder picker must not overwrite a newer relink")
        } catch TransferJournal.Failure.invalidTransition {}
        XCTAssertEqual(try targets.map { try Data(contentsOf: $0) }, data)
        try Data("changed".utf8).write(to: targets[1])
        let changed = try await reopened.admission(for: key, force: false, volumeAt: volumes)
        XCTAssertEqual(changed, .needsVerification)
    }

    func testRelinkPreservesOriginalHistoryAndVerifiesSelectedBytesWithoutCopying() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalVolume = UUID(), movedVolume = UUID()
        let movedFolder = root.appendingPathComponent("selected", isDirectory: true)
        try FileManager.default.createDirectory(at: movedFolder, withIntermediateDirectories: false)
        let movedPath = movedFolder.path
        let available: @Sendable (URL) -> UUID? = { $0.path == movedPath ? movedVolume : originalVolume }
        let destination = try TransferDestination.reserve(in: root, volumeAt: available)
        let original = destination.directory.appendingPathComponent("original.mp4")
        let moved = movedFolder.appendingPathComponent("renamed.mp4")
        let wrong = movedFolder.appendingPathComponent("wrong.mp4")
        let bytes = Data([1, 2, 3])
        let wrongBytes = Data([1, 2, 4])
        try bytes.write(to: original)
        try wrongBytes.write(to: wrong)
        let path = root.appendingPathComponent("journal")
        let journal = TransferJournal(directory: path)
        let key = "v1:youtube:abcdefghijk"
        let id = try await journal.begin(destination: destination, mediaIdentity: key)
        let evidence = try XCTUnwrap(destination.captureEvidence(for: [original.path]))
        try await journal.complete(id, files: [original.path], fileEvidence: evidence)
        try FileManager.default.moveItem(at: original, to: moved)
        try await journal.relink(id, to: moved, volumeAt: available)
        do {
            try await journal.relink(id, to: wrong, volumeAt: available)
            XCTFail("different bytes must not replace a verified link")
        } catch TransferJournal.Failure.relinkNotVerified {}
        let reopened = TransferJournal(directory: path)
        let records = try await reopened.recover()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.files, [original.path])
        XCTAssertEqual(records.first?.volumeID, originalVolume)
        XCTAssertEqual(records.first?.relink?.volumeID, movedVolume)
        XCTAssertEqual(records.first?.relink?.file.path, moved.path)
        XCTAssertEqual(records.first?.outputLabel, "renamed.mp4")
        XCTAssertEqual(try Data(contentsOf: moved), bytes)
        XCTAssertEqual(try Data(contentsOf: wrong), wrongBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let existing = try await reopened.admission(for: key, force: false, volumeAt: available)
        let offline = try await reopened.admission(for: key, force: false, volumeAt: {
            $0.path == movedPath ? nil : originalVolume
        })
        XCTAssertEqual(existing, .existing)
        XCTAssertEqual(offline, .storageUnavailable)
        let verified = try await reopened.checkCompletedFiles(id, volumeAt: available)
        XCTAssertEqual(verified, .verified)
        let importable = try await reopened.checkedCompletedFiles(id, volumeAt: available)
        XCTAssertEqual(importable.verifiedURLs, [moved])
        let blockedImport = try await reopened.checkedCompletedFiles(id, volumeAt: {
            $0.path == movedPath ? nil : originalVolume
        })
        XCTAssertEqual(blockedImport.status, .unavailable)
        XCTAssertTrue(blockedImport.verifiedURLs.isEmpty)

        // A broken unrelated record must not block an explicit relink or
        // let the relink write over that unrelated record.
        let unrelated = path.appendingPathComponent(UUID().uuidString).appendingPathExtension("json")
        let invalid = Data("incomplete fixture".utf8)
        try invalid.write(to: unrelated)
        try await reopened.relink(id, to: moved, volumeAt: available)
        XCTAssertEqual(try Data(contentsOf: unrelated), invalid)
        let snapshot = try await reopened.historySnapshot()
        XCTAssertEqual(snapshot.records.map(\.id), [id])
        XCTAssertEqual(snapshot.unreadableCount, 1)
        let held = try await reopened.admission(for: key, force: true, volumeAt: available)
        XCTAssertEqual(held, .needsVerification, "A partial display snapshot must not authorize duplicate admission")
    }

    func testAdmissionRechecksContentAndVolumeBeforeSkippingOrAllowingDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = UUID()
        let available: @Sendable (URL) -> UUID? = { _ in volume }
        let destination = try TransferDestination.reserve(in: root, volumeAt: available)
        let file = destination.directory.appendingPathComponent("movie.mp4")
        try Data([1, 2, 3]).write(to: file)
        let path = root.appendingPathComponent("journal")
        let journal = TransferJournal(directory: path)
        let key = "v1:youtube:abcdefghijk"
        let fresh = try await journal.admission(for: key, force: false, volumeAt: available)
        XCTAssertEqual(fresh, .new)
        let id = try await journal.begin(destination: destination, mediaIdentity: key)
        let active = try await journal.admission(for: key, force: true, volumeAt: available)
        XCTAssertEqual(active, .active)
        let evidence = try XCTUnwrap(destination.captureEvidence(for: [file.path]))
        try await journal.complete(id, files: [file.path], fileEvidence: evidence)
        let reopened = TransferJournal(directory: path)
        let existing = try await reopened.admission(for: key, force: false, volumeAt: available)
        let forced = try await reopened.admission(for: key, force: true, volumeAt: available)
        XCTAssertEqual(existing, .existing)
        XCTAssertEqual(forced, .forced)
        try Data([1, 2, 4]).write(to: file)
        let changed = try await reopened.admission(for: key, force: false, volumeAt: available)
        XCTAssertEqual(changed, .needsVerification)
        try FileManager.default.removeItem(at: file)
        let missing = try await reopened.admission(for: key, force: false, volumeAt: available)
        let disconnected = try await reopened.admission(for: key, force: true, volumeAt: { _ in nil })
        XCTAssertEqual(missing, .missing)
        XCTAssertEqual(disconnected, .storageUnavailable)
        let checkedMissing = try await reopened.checkCompletedFiles(id, volumeAt: available)
        let checkedOffline = try await reopened.checkCompletedFiles(id, volumeAt: { _ in nil })
        XCTAssertEqual(checkedMissing, .missing)
        XCTAssertEqual(checkedOffline, .unavailable)
        let records = try await reopened.recover()
        let completed = try XCTUnwrap(records.first)
        XCTAssertEqual(completed.missingFileReviewURL(evidence: checkedMissing)?.absoluteString,
                       "https://www.youtube.com/watch?v=abcdefghijk")
        XCTAssertNil(completed.missingFileReviewURL(evidence: checkedOffline))
        try FileManager.default.removeItem(at: destination.directory)
        let missingFolder = try await reopened.admission(for: key, force: false, volumeAt: available)
        XCTAssertEqual(missingFolder, .missing)
    }

    func testCompletionEvidencePersistsAndOldRecordsDecodeWithoutIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = try TransferDestination.reserve(in: root)
        let file = destination.directory.appendingPathComponent("movie.mp4")
        try Data([1, 2, 3]).write(to: file)
        let path = root.appendingPathComponent("journal")
        let journal = TransferJournal(directory: path)
        let id = try await journal.begin(destination: destination, mediaIdentity: "v1:youtube:abcdefghijk")
        let evidence = try XCTUnwrap(destination.captureEvidence(for: [file.path]))
        try await journal.complete(id, files: [file.path], fileEvidence: evidence)
        let recovered = try await TransferJournal(directory: path).recover()
        XCTAssertEqual(recovered.first?.state, .completed)
        XCTAssertEqual(recovered.first?.fileEvidence, evidence)
        let legacy = TransferJournal.Record(id: id, directory: destination.directory.path, started: Date(),
                                            state: .completed, files: [file.path])
        let bytes = try JSONEncoder().encode(legacy)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("fileEvidence"))
        XCTAssertNil(try JSONDecoder().decode(TransferJournal.Record.self, from: bytes).fileEvidence)
    }

    func testArchiveSnapshotRetainsOnlyMatchingCompletedRowsAndReportsUnrelatedDamage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = "v1:youtube:abcdefghijk"
        let differentKey = "v1:youtube:Abcdefghijk"
        let date = Date(timeIntervalSince1970: 1000)
        let oldest = TransferJournal.Record(id: UUID(), directory: "/fixture", started: date,
            mediaIdentity: key, state: .completed, files: ["/fixture/old.mp4"])
        let newest = TransferJournal.Record(id: UUID(), directory: "/fixture", started: date.addingTimeInterval(1),
            mediaIdentity: key, state: .completed, files: ["/fixture/new.mp4"])
        let interrupted = TransferJournal.Record(id: UUID(), directory: "/fixture", started: date,
            mediaIdentity: key, state: .interrupted, files: [])
        let unrelated = TransferJournal.Record(id: UUID(), directory: "/fixture", started: date,
            mediaIdentity: differentKey, state: .completed, files: ["/fixture/other.mp4"])
        for record in [oldest, newest, interrupted, unrelated] {
            try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("\(record.id.uuidString).json"))
        }
        let damaged = directory.appendingPathComponent("\(UUID().uuidString).json")
        try Data("incomplete".utf8).write(to: damaged)
        let journal = TransferJournal(directory: directory)
        let scoped = try await journal.archiveHistorySnapshot(for: [key])
        XCTAssertEqual(scoped.records, [newest, oldest])
        XCTAssertEqual(scoped.unreadableCount, 1)
        let full = try await journal.historySnapshot()
        XCTAssertEqual(Set(full.records.map(\.id)), [oldest.id, newest.id, interrupted.id, unrelated.id])
        let admission = try await journal.admission(for: key, force: true)
        XCTAssertEqual(admission, .needsVerification)
    }

    func testDuplicateAdmissionHoldsIfJournalChangesDuringFileProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("journal")
        let journal = TransferJournal(directory: directory)
        let volume = UUID(), key = "v1:youtube:abcdefghijk"
        let destination = try TransferDestination.reserve(in: root, volumeAt: { _ in volume })
        let output = destination.directory.appendingPathComponent("output.mp4")
        try Data([1]).write(to: output)
        let id = try await journal.begin(destination: destination, mediaIdentity: key)
        let evidence = try XCTUnwrap(destination.captureEvidence(for: [output.path]))
        try await journal.complete(id, files: [output.path], fileEvidence: evidence)

        let damaged = directory.appendingPathComponent("\(UUID().uuidString).json")
        let entered = expectation(description: "Checking the copy against its volume")
        entered.assertForOverFulfill = false
        let release = DispatchSemaphore(value: 0)
        let probe = Task {
            try await journal.admission(for: key, force: true, volumeAt: { _ in
                entered.fulfill()
                _ = release.wait(timeout: .now() + .seconds(5))
                release.signal()
                return volume
            })
        }
        defer { release.signal(); probe.cancel() }
        await fulfillment(of: [entered], timeout: 2)
        try Data("incomplete".utf8).write(to: damaged, options: .atomic)
        release.signal()
        let admission = try await probe.value
        XCTAssertEqual(admission, .needsVerification)
    }

    func testRecoverySearchUsesReadableStatusesAndOutputPaths() {
        let complete = TransferJournal.Record(id: UUID(), directory: "/fixture/attempt",
            started: Date(), state: .completed, files: ["/fixture/attempt/short film.mp4"])
        let interrupted = TransferJournal.Record(id: UUID(), directory: "/fixture/offline",
            started: Date(), state: .interrupted, files: [])
        XCTAssertEqual(complete.outputLabel, "short film.mp4")
        XCTAssertEqual(interrupted.outputLabel, "offline")
        XCTAssertEqual(TransferJournal.Record.matching([complete, interrupted], query: " INTERRUPTED "), [interrupted])
        XCTAssertEqual(TransferJournal.Record.matching([complete, interrupted], query: "film"), [complete])
        XCTAssertEqual(TransferJournal.Record.matching([complete, interrupted], query: " "), [complete, interrupted])
        XCTAssertEqual(TransferJournal.Record.matching([complete, interrupted], query: "", state: .interrupted), [interrupted])
        XCTAssertTrue(TransferJournal.Record.matching([complete, interrupted], query: "film", state: .interrupted).isEmpty)
    }

    func testRecoveredTransferStaysPendingUntilOwnerReleasesLease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = try TransferDestination.reserve(in: root)
        let path = root.appendingPathComponent("journal")
        let journal = TransferJournal(directory: path)
        let initial = try await journal.recover()
        XCTAssertTrue(initial.isEmpty)
        let id = try await journal.begin(destination: destination)
        let owned = try await journal.recover()
        XCTAssertEqual(owned.map(\.state), [.pending])
        let output = destination.directory.appendingPathComponent("retained.part")
        try Data([1]).write(to: output)
        let reopened = TransferJournal(directory: path)
        let recovered = try await reopened.recover()
        XCTAssertEqual(recovered.map(\.id), [id])
        XCTAssertEqual(recovered.map(\.state), [.pending])
        XCTAssertEqual(recovered.first?.volumeID, destination.volumeID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertTrue(recovered.allSatisfy { $0.files.isEmpty })
        await journal.stopTracking(id)
        let stopped = try await reopened.recover()
        XCTAssertEqual(stopped.map(\.state), [.interrupted])
        XCTAssertEqual(try Data(contentsOf: output), Data([1]))
    }
}
