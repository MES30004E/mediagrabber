import Foundation
import XCTest
@testable import MediaGrabber
@testable import MorganBackendClient

final class BatchScaleTests: XCTestCase {
    private func identity(_ index: Int) -> String { "v1:youtube:" + String(format: "%011d", index) }

    private func scratch() throws -> URL {
        let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        return parent
    }

    /// Runs one confirmed batch of made-up items through the real worker.
    private func runBatch(
        of count: Int, in parent: URL, journal: TransferJournal, choices: [Int: TransferPreferences] = [:], pause: BatchPause? = nil,
        batchPaused: @escaping @MainActor @Sendable (BatchRun) -> Void = { _ in },
        itemUpdated: @escaping @MainActor @Sendable (BatchRun, BatchRun.Update) -> Void = { _, _ in }
    ) async throws -> (ReviewedTransfer.BatchResult, BatchRun) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let python = try XCTUnwrap(ProcessInfo.processInfo.environment["MORGAN_TEST_PYTHON"])
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.appendingPathComponent("src").path
        environment["MEDIAGRABBER_FIXTURE_BATCH_SIZE"] = "\(count)"
        let service = PreviewService(configuration: WorkerConfiguration(executable: URL(fileURLWithPath: python),
            arguments: [root.appendingPathComponent("tests/backend_transfer_fixture.py").path],
            workingDirectory: root, environment: environment))
        return try await service.withReviewedPreview(["https://example.test/reviewed-fixture"]) { preview, owner in
            let rows = preview.state.tableRows
            let review = try ArchiveBatchReview.evaluate(rows.map { $0.item.mediaIdentity }, active: []) { _ in .new }
            let run = await MainActor.run {
                BatchRun(items: rows.map { .init(id: $0.id, title: $0.item.title, initial: .waiting) })
            }
            let result = try await ReviewedTransfer.batch(selection: preview.state, preview: preview, owner: owner,
                parent: parent, journal: journal,
                confirmed: .init(request: preview.requestID, sources: rows.map(\.id), review: review),
                overrides: Dictionary(uniqueKeysWithValues: choices.map { (rows[$0.key].id, $0.value) }),
                pause: pause, run: run, batchPaused: { batchPaused(run) },
                itemUpdated: { run.apply($0); itemUpdated(run, $0) })
            return (result, run)
        }
    }

    func testEightHundredItemBatchCompletesThroughTheRealWorkerAndKeepsEveryRecord() async throws {
        let count = 800
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let journal = TransferJournal(directory: parent.appendingPathComponent("journal"))
        let (result, run) = try await runBatch(of: count, in: parent, journal: journal)
        XCTAssertEqual(result, .init(completed: count))
        let completed = await MainActor.run { run.completedCount }
        XCTAssertEqual(completed, count)
        let records = try await TransferJournal(directory: parent.appendingPathComponent("journal")).recover()
        XCTAssertEqual(records.count, count)
        XCTAssertEqual(Set(records.compactMap(\.mediaIdentity)).count, count)
        XCTAssertTrue(records.allSatisfy { $0.state == .completed })
        let receipt = try await journal.latestBatchReceipt()
        XCTAssertEqual(receipt?.state, .finished)
        XCTAssertEqual(receipt?.result, result)
        // Each item scans the journal twice. Settled records are read once and
        // only the item's own changes are read again.
        let decoded = await journal.recordDecodeCount
        XCTAssertLessThan(decoded, count * 5)
    }

    func testStoppingALargeBatchLeavesEveryRemainingItemRecoverableAfterRelaunch() async throws {
        let count = 800, stopAfter = 100
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appendingPathComponent("journal")
        var audio = TransferPreferences(); audio.quality = .hd
        var journal: TransferJournal? = TransferJournal(directory: directory)
        let (completions, signal) = AsyncStream<Void>.makeStream()
        let batch = Task { [journal, audio] in
            try await runBatch(of: count, in: parent, journal: journal!, choices: [count - 1: audio],
                               itemUpdated: { run, _ in if run.completedCount == stopAfter { signal.finish() } })
        }
        for await _ in completions {}
        batch.cancel()
        do {
            _ = try await batch.value
            XCTFail("A stopped batch must not report completion")
        } catch let stopped as ReviewedTransfer.BatchInterrupted {
            XCTAssertTrue(stopped.cancelled)
        }
        journal = nil

        let reopened = TransferJournal(directory: directory)
        let saved = try await reopened.latestBatchReceipt()
        let receipt = try XCTUnwrap(saved)
        XCTAssertEqual(receipt.state, .interrupted)
        let records = try await reopened.recover()
        let completed = Set(records.filter { $0.state == .completed }.compactMap(\.mediaIdentity))
        XCTAssertGreaterThanOrEqual(completed.count, stopAfter)
        XCTAssertLessThan(completed.count, count)
        let plan = try await reopened.batchPlan(for: receipt.id)
        let review = try XCTUnwrap(TransferJournal.Record.batchFreshReview(records, receipt: receipt, plan: plan))
        let expected = Set((0..<count).map(identity)).subtracting(completed)
        XCTAssertEqual(Set(review.links), Set(expected.compactMap { TransferJournal.freshReviewURL(for: $0)?.absoluteString }))
        XCTAssertEqual(review.links.count, expected.count)
        XCTAssertEqual(review.missingLinkCount, 0)
        XCTAssertEqual(review.choices, [identity(count - 1): audio])
    }

    func testPausingALargeBatchThenCancellingTheRestFinishesWithoutMoreDownloads() async throws {
        let count = 800, pauseAfter = 50
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let journal = TransferJournal(directory: parent.appendingPathComponent("journal"))
        let pause = await MainActor.run { BatchPause() }
        let (result, run) = try await runBatch(of: count, in: parent, journal: journal, pause: pause,
            batchPaused: { run in run.cancelWaiting(run.allWaiting, notifying: pause) },
            itemUpdated: { run, _ in if run.completedCount == pauseAfter { pause.pause() } })
        XCTAssertEqual(result, ReviewedTransfer.BatchResult(completed: pauseAfter, cancelled: count - pauseAfter))
        let cancelled = await MainActor.run { run.count(in: .unfinished) }
        XCTAssertEqual(cancelled, count - pauseAfter)
        let records = try await journal.recover()
        XCTAssertEqual(records.count, pauseAfter)
        let receipt = try await journal.latestBatchReceipt()
        XCTAssertEqual(receipt?.state, .finished)
    }

    private func write(_ record: TransferJournal.Record, in directory: URL) throws {
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent(record.id.uuidString + ".json"), options: .atomic)
    }

    func testRepeatedChecksReadALongHistoryOnce() async throws {
        let count = 2_000
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appendingPathComponent("journal")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for index in 0..<count {
            try write(.init(id: UUID(), directory: parent.path, started: Date(), mediaIdentity: identity(index),
                            state: .interrupted, files: []), in: directory)
        }
        let journal = TransferJournal(directory: directory)
        for pass in 0..<5 {
            let decision = try await journal.admission(for: identity(9_000 + pass), force: false)
            XCTAssertEqual(decision, .new)
        }
        let decoded = await journal.recordDecodeCount
        XCTAssertEqual(decoded, count)
    }

    func testScanNoticesRecordsChangedRemovedDamagedOrAddedByAnotherWriter() async throws {
        let parent = try scratch()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appendingPathComponent("journal")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var records = (0..<4).map {
            TransferJournal.Record(id: UUID(), directory: parent.path, started: Date(timeIntervalSince1970: Double(100 - $0)),
                                   mediaIdentity: identity($0), state: .interrupted, files: [])
        }
        for record in records { try write(record, in: directory) }
        let journal = TransferJournal(directory: directory)
        let first = try await journal.recover()
        XCTAssertEqual(first, records)
        records[0].reviewedTitle = "Changed elsewhere"
        try write(records[0], in: directory)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(records[1].id.uuidString + ".json"))
        records.remove(at: 1)
        let added = TransferJournal.Record(id: UUID(), directory: parent.path, started: Date(timeIntervalSince1970: 1),
                                           mediaIdentity: identity(9), state: .interrupted, files: [])
        try write(added, in: directory)
        records.append(added)
        let second = try await journal.recover()
        XCTAssertEqual(second, records)
        // Same length and in place, so only the file times reveal it.
        let damaged = directory.appendingPathComponent(records[1].id.uuidString + ".json")
        let size = try Data(contentsOf: damaged).count
        let handle = try FileHandle(forWritingTo: damaged)
        try handle.write(contentsOf: Data(repeating: 0x20, count: size))
        try handle.close()
        let snapshot = try await journal.historySnapshot()
        XCTAssertEqual(snapshot.unreadableCount, 1)
        XCTAssertEqual(snapshot.records, [records[0], records[2], records[3]])
    }

    func testItemChoicesSurviveARelaunchAndReturnOnlyToTheirOwnItems() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        var audio = TransferPreferences(); audio.output = .mp3
        var invalid = TransferPreferences(); invalid.audioLanguage = "not valid!"
        var owner: TransferJournal? = TransferJournal(directory: directory)
        let id = try await owner!.beginBatchReceipt(selectedCount: 3, planned: ["v1:vimeo:1", "v1:vimeo:2", "v1:vimeo:3"],
            choices: ["v1:vimeo:1": audio, "v1:vimeo:2": invalid, "https://example.test/?token=fixture": audio])
        owner = nil
        let reopened = TransferJournal(directory: directory)
        let saved = try await reopened.latestBatchReceipt()
        let receipt = try XCTUnwrap(saved)
        let plan = try await reopened.batchPlan(for: id)
        XCTAssertEqual(plan?.choices, ["v1:vimeo:1": audio])
        let review = try XCTUnwrap(TransferJournal.Record.batchFreshReview([], receipt: receipt, plan: plan))
        XCTAssertEqual(review.links.count, 3)
        XCTAssertEqual(review.choices, ["v1:vimeo:1": audio])
        let first = UUID(), repeated = UUID(), other = UUID(), unknown = UUID()
        XCTAssertEqual(FreshReviewInput.restored(review.choices, to: [
            (other, "v1:vimeo:2"), (unknown, nil), (first, "v1:vimeo:1"), (repeated, "v1:vimeo:1"),
        ]), [first: audio])
    }

    func testFinishedBatchKeepsItsPlanOnlyForFailedItemsWithChoices() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = TransferJournal(directory: directory)
        var audio = TransferPreferences(); audio.output = .mp3
        for (failed, choices, kept) in [(1, ["v1:vimeo:1": audio], true), (1, [:], false), (0, ["v1:vimeo:1": audio], false)] {
            let id = try await journal.beginBatchReceipt(selectedCount: 2, planned: ["v1:vimeo:1", "v1:vimeo:2"], choices: choices)
            try await journal.updateBatchReceipt(id, result: .init(completed: 2 - failed, failed: failed), state: .finished)
            let plan = try await journal.batchPlan(for: id)
            XCTAssertEqual(plan != nil, kept)
        }
    }

    func testWorkerPathsThroughAFolderAliasStillNameTheReservedFolder() throws {
        let parent = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("mediagrabber-alias-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let destination = try TransferDestination.reserve(in: parent)
        let name = destination.directory.lastPathComponent
        let real = parent.path + "/" + name + "/clip.mp4"
        try Data("fixture".utf8).write(to: URL(fileURLWithPath: real))
        XCTAssertNoThrow(try destination.validateOutputs(destination.reportedOutputs([real])))
        let outside = [parent.path + "/clip.mp4", parent.path + "/" + name + "/../clip.mp4", "/private/tmp/clip.mp4"]
        XCTAssertEqual(destination.reportedOutputs(outside), outside)
        for path in outside { XCTAssertThrowsError(try destination.validateOutputs([path])) }
    }

    func testSimultaneousLibraryWritersNeverMistakeANewLockForAnUnsafeFile() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        for round in 0..<200 {
            let url = directory.appendingPathComponent("\(round)/library.json")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: false)
            await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        do { _ = try LibraryFile(url: url).update { _ in ((), false) }; return true }
                        catch LibraryFile.InvalidCatalog.busy { return true }
                        catch { return false }
                    }
                }
                for await safe in group { XCTAssertTrue(safe) }
            }
        }
    }
}
