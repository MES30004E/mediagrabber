import Foundation
import MorganBackendClient
import XCTest
@testable import MediaGrabber

final class TransferProgressTests: XCTestCase {
    func testCancelledWaitingItemsAreAccountedForInReceipts() throws {
        let result = ReviewedTransfer.BatchResult(completed: 1, cancelled: 2)
        XCTAssertEqual(ReviewedTransfer.BatchProgress(selected: 4, result: result).remaining, 1)
        XCTAssertTrue(result.summary.contains("2 cancelled"))
        let receipt = BatchReceipt(id: UUID(), started: .distantPast, selectedCount: 3, state: .finished, result: result)
        XCTAssertTrue(receipt.valid)
        let decoded = try JSONDecoder().decode(BatchReceipt.self, from: JSONEncoder().encode(receipt))
        XCTAssertEqual(decoded.result.cancelled, 2)
        var invalid = decoded
        invalid.result.cancelled = 3
        XCTAssertFalse(invalid.valid)

        let old = #"{"completed":1,"warnings":0,"existing":0,"held":0,"repeated":0}"#
        let previous = try JSONDecoder().decode(ReviewedTransfer.BatchResult.self, from: Data(old.utf8))
        XCTAssertNil(previous.cancelled)
        XCTAssertEqual(previous.accountedFor, 1)
    }

    func testDeferredChecksRemainAHeldSubsetInProgressAndReceipts() throws {
        let result = ReviewedTransfer.BatchResult(completed: 2, held: 3, deferredChecks: 2)
        XCTAssertEqual(result.accountedFor, 5)
        XCTAssertTrue(result.summary.contains("2 held pending a file check"))
        XCTAssertEqual(ReviewedTransfer.BatchProgress(selected: 6, result: result).remaining, 1)
        let receipt = BatchReceipt(id: UUID(), started: .distantPast, selectedCount: 5, state: .finished, result: result)
        XCTAssertTrue(receipt.valid)
        let reopened = try JSONDecoder().decode(BatchReceipt.self, from: JSONEncoder().encode(receipt))
        XCTAssertEqual(reopened.result, result)
        var invalid = reopened
        invalid.result.deferredChecks = 4
        XCTAssertFalse(invalid.valid)
    }

    func testOnlyForwardWorkExtendsTransferInactivityDeadline() async {
        let activity = ReviewedTransfer.Activity(now: 0)
        await activity.observe(stage: "Downloading", bytes: 10, fragment: 1, now: 1)
        await activity.observe(stage: "Downloading", bytes: 9, fragment: 1, now: 2)
        await activity.observe(stage: "Downloading", bytes: 10, fragment: 1, now: 3)
        let afterRepeat = await activity.timeRemaining(idleLimit: 4, now: 5)
        XCTAssertEqual(afterRepeat, 0)
        await activity.observe(stage: "Downloading", bytes: 10, fragment: 2, now: 6)
        let afterFragment = await activity.timeRemaining(idleLimit: 4, now: 7)
        XCTAssertEqual(afterFragment, 3)
        await activity.observe(stage: "Muxing", bytes: 0, fragment: nil, now: 8)
        await activity.observe(stage: "Muxing", bytes: 1, fragment: nil, now: 9)
        let afterStage = await activity.timeRemaining(idleLimit: 4, now: 10)
        XCTAssertEqual(afterStage, 3)
    }

    func testBatchProgressDoesNotCountSkippedOrFailedItemsAsRemaining() {
        let progress = ReviewedTransfer.BatchProgress(selected: 9,
            result: .init(completed: 2, existing: 1, held: 1, repeated: 2, failed: 1))
        XCTAssertEqual(progress.remaining, 2)
        XCTAssertTrue(progress.label.contains("1 failed"))
        XCTAssertTrue(progress.label.hasSuffix("2 remaining"))
    }

    func testUnknownTotalRemainsIndeterminateEvenIfPercentIsProvided() throws {
        let result = TransferProgressSnapshot(try event(total: nil, percent: 50, estimated: true))
        XCTAssertNil(result.fraction)
        XCTAssertFalse(result.estimated)
        XCTAssertEqual(result.downloadedBytes, 12)
        XCTAssertEqual(result.bytesPerSecond, 6)
    }

    func testKnownAndEstimatedTotalsRemainDistinct() throws {
        XCTAssertEqual(TransferProgressSnapshot(try event(total: 24, percent: 50, estimated: true)).fraction, 0.5)
        XCTAssertTrue(TransferProgressSnapshot(try event(total: 24, percent: 50, estimated: true)).estimated)
        XCTAssertFalse(TransferProgressSnapshot(try event(total: 24, percent: 50, estimated: false)).estimated)
    }

    func testZeroTotalAndInvalidPercentDoNotMasqueradeAsCompletion() throws {
        XCTAssertNil(TransferProgressSnapshot(try event(total: 0, percent: 100, estimated: true)).fraction)
        XCTAssertNil(TransferProgressSnapshot(try event(total: 24, percent: -1, estimated: false)).fraction)
    }

    private func event(total: Double?, percent: Double?, estimated: Bool) throws -> MorganBackendClient.Progress {
        let payload: [String: Any] = [
            "stage": "Downloading", "downloaded_bytes": 12, "speed_bytes_per_second": 6,
            "total_bytes": total.map { $0 as Any } ?? NSNull(),
            "percent": percent.map { $0 as Any } ?? NSNull(), "total_is_estimate": estimated
        ]
        return try JSONDecoder().decode(MorganBackendClient.Progress.self,
                                        from: JSONSerialization.data(withJSONObject: payload))
    }
}
