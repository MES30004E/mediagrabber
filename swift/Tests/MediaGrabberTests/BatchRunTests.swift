import Foundation
import XCTest
@testable import MediaGrabber

final class BatchRunTests: XCTestCase {
    @MainActor
    func testFreshReviewKeepsBatchOrderAndReportsUnrecoverableAndRepeatedLinks() async {
        let failed = UUID(), unknown = UUID(), done = UUID(), pending = UUID(), repeatID = UUID(), cancelled = UUID()
        let run = BatchRun(items: [
            .init(id: failed, title: "Failed", initial: .waiting, mediaIdentity: "v1:youtube:aBcDeFg-_12"),
            .init(id: unknown, title: "Private link", initial: .waiting, mediaIdentity: "v1:dailymotion:kPrivateID"),
            .init(id: done, title: "Already exists", initial: .existing, mediaIdentity: "v1:vimeo:123456"),
            .init(id: pending, title: "Not started", initial: .waiting, mediaIdentity: "v1:vimeo:987654"),
            .init(id: repeatID, title: "Repeated link", initial: .waiting, mediaIdentity: "v1:vimeo:987654"),
            .init(id: cancelled, title: "Cancelled", initial: .waiting, mediaIdentity: "v1:dailymotion:xAbC123"),
        ])
        run.apply(.init(id: failed, status: .failed))
        run.cancelWaiting([cancelled])
        let selection: Set<UUID> = [cancelled, repeatID, pending, done, unknown, failed]
        XCTAssertNil(run.freshReview(for: selection))
        run.finish()
        let review = run.freshReview(for: selection)
        XCTAssertEqual(review?.links, ["https://www.youtube.com/watch?v=aBcDeFg-_12", "https://vimeo.com/987654",
                                      "https://www.dailymotion.com/video/xAbC123"])
        XCTAssertEqual(review?.missingLinkCount, 1)
        XCTAssertEqual(review?.duplicateLinkCount, 1)
        XCTAssertNil(run.freshReview(for: [done]))
        XCTAssertEqual(run.page(0).map(\.status), [.failed, .notStarted, .existing, .notStarted, .notStarted, .cancelled])
    }

    @MainActor
    func testCancelCheckedSelectionLeavesAlreadyStartingAndHeldRowsAlone() async {
        let started = UUID(), queued = UUID(), held = UUID()
        let run = BatchRun(items: [
            .init(id: started, title: "Already starting", initial: .waiting),
            .init(id: queued, title: "Waiting", initial: .waiting),
            .init(id: held, title: "Offline", initial: .held),
        ])
        let confirmed = run.waiting(in: [started, queued, held])
        XCTAssertEqual(confirmed, [started, queued])
        XCTAssertEqual(run.beginChecking(started), .start)
        XCTAssertEqual(run.cancelWaiting(confirmed), 1)
        XCTAssertEqual(run.beginChecking(queued), .cancelled)
        XCTAssertEqual(run.page(0).map(\.status), [.checking, .cancelled, .held])
        run.finish()
        XCTAssertTrue(run.waiting(in: confirmed).isEmpty)
    }

    @MainActor
    func testCancelAllWaitingSpansPagesAndSparesItemThatStartedDuringConfirmation() async {
        let items = (0..<5_000).map { BatchRun.Item(id: UUID(), title: "Fixture \($0)", initial: $0 == 250 ? .held : .waiting) }
        let run = BatchRun(items: items)
        XCTAssertEqual(run.beginChecking(items[0].id), .start)
        run.apply(.init(id: items[0].id, status: .completed))
        let confirmed = run.allWaiting
        XCTAssertEqual(confirmed.count, 4_998)

        XCTAssertEqual(run.beginChecking(items[1].id), .start)
        XCTAssertEqual(run.cancelWaiting(confirmed), 4_997)
        XCTAssertTrue(run.allWaiting.isEmpty)
        XCTAssertEqual(run.page(0).prefix(3).map(\.status), [.completed, .checking, .cancelled])
        XCTAssertEqual(run.page(1)[50].status, .held)
        XCTAssertEqual(run.page(24).last?.status, .cancelled)
        XCTAssertEqual(run.cancelWaiting(confirmed), 0)
    }

    @MainActor
    func testForceShowsVerifiedCopiesAsWaitingAndNeverPromotesHeldRows() async {
        let decisions: [ArchiveBatchReview.Decision] = [.ready, .existing, .held, .deferred, .repeated]
        XCTAssertEqual(decisions.map { BatchRun.Status(decision: $0, forceVerified: false) },
                       [.waiting, .existing, .held, .deferred, .repeated])
        XCTAssertEqual(decisions.map { BatchRun.Status(decision: $0, forceVerified: true) },
                       [.waiting, .waiting, .held, .deferred, .repeated])
    }

    @MainActor
    func testClearCompletedLeavesRunningHeldAndWaitingItemsInOrder() async {
        let finished = UUID(), warning = UUID(), active = UUID(), held = UUID(), waiting = UUID()
        let run = BatchRun(items: [
            .init(id: finished, title: "First", initial: .waiting),
            .init(id: warning, title: "With warning", initial: .waiting),
            .init(id: active, title: "Current", initial: .waiting),
            .init(id: held, title: "Offline", initial: .held),
            .init(id: waiting, title: "Next", initial: .waiting)
        ])
        run.apply(.init(id: finished, status: .downloading))
        run.apply(.init(id: finished, status: .completed))
        run.apply(.init(id: warning, status: .downloading))
        run.apply(.init(id: warning, status: .completedWithWarnings))
        run.apply(.init(id: active, status: .downloading))

        XCTAssertEqual(run.completedCount, 2)
        let completedAtConfirmation = run.completedIDs
        run.apply(.init(id: active, status: .completed))
        run.clearCompleted(completedAtConfirmation)
        XCTAssertEqual(run.page(0).map(\.id), [active, held, waiting])
        XCTAssertEqual(run.page(0).map(\.status), [.completed, .held, .waiting])
        XCTAssertEqual(run.completedCount, 1)
    }

    @MainActor
    func testStoppedRunKeepsFailuresAndSeparatesInterruptedFromNeverStarted() async {
        let failed = UUID(), active = UUID(), waiting = UUID(), duplicate = UUID()
        let run = BatchRun(items: [
            .init(id: failed, title: "Failed", initial: .waiting),
            .init(id: active, title: "Current", initial: .waiting),
            .init(id: waiting, title: "Next", initial: .waiting),
            .init(id: duplicate, title: "Repeated", initial: .repeated)
        ])
        run.apply(.init(id: failed, status: .downloading))
        run.apply(.init(id: failed, status: .failed))
        run.apply(.init(id: active, status: .downloading))
        run.finish()
        run.apply(.init(id: active, status: .completed))
        run.clearCompleted(run.completedIDs)
        XCTAssertEqual(run.page(0).map(\.status), [.failed, .interrupted, .notStarted, .repeated])
    }

    @MainActor
    func testRunPaginatesFiveThousandRowsAndHandlesEmptyLastPage() async {
        let items = (0..<5_000).map { BatchRun.Item(id: UUID(), title: "Fixture \($0)", initial: .waiting) }
        let run = BatchRun(items: items)
        XCTAssertEqual(run.pageCount, 25)
        XCTAssertEqual(run.page(24).map(\.title), (4_800..<5_000).map { "Fixture \($0)" })
        for item in items.suffix(200) {
            run.apply(.init(id: item.id, status: .downloading))
            run.apply(.init(id: item.id, status: .completed))
        }
        run.clearCompleted(run.completedIDs)
        XCTAssertEqual(run.pageCount, 24)
        XCTAssertTrue(run.page(24).isEmpty)
        XCTAssertEqual(run.page(23).last?.title, "Fixture 4799")
    }

    @MainActor
    func testFilteredPagesKeepBatchOrderWhenEarlierItemsChangeStatus() async {
        let items = (0..<5_000).map { BatchRun.Item(id: UUID(), title: "Fixture \($0)", initial: .waiting) }
        let run = BatchRun(items: items)
        for index in (1...201).reversed() {
            run.apply(.init(id: items[index].id, status: .failed))
        }
        XCTAssertEqual(run.count(in: .unfinished), 201)
        XCTAssertEqual(run.pageCount(in: .unfinished), 2)
        XCTAssertEqual(run.page(1, in: .unfinished).map(\.id), [items[201].id])
        XCTAssertEqual(run.visibleSelection([items[200].id, items[201].id, items[202].id], on: 1, in: .unfinished),
                       [items[201].id])

        run.apply(.init(id: items[0].id, status: .failed))
        XCTAssertEqual(run.page(1, in: .unfinished).map(\.id), [items[200].id, items[201].id])
        XCTAssertEqual(run.page(0, in: .waiting).first?.id, items[202].id)
        XCTAssertEqual(run.page(24).last?.id, items[4_999].id)
    }

    @MainActor
    func testFilteredOutcomeMovesOnFinishAndClearingKeepsOtherRows() async {
        let held = UUID(), complete = UUID(), running = UUID(), waiting = UUID(), cancelled = UUID()
        let run = BatchRun(items: [
            .init(id: held, title: "Held", initial: .held),
            .init(id: complete, title: "Complete", initial: .waiting),
            .init(id: running, title: "Running", initial: .waiting),
            .init(id: waiting, title: "Waiting", initial: .waiting),
            .init(id: cancelled, title: "Cancelled", initial: .waiting),
        ])
        run.apply(.init(id: complete, status: .completedWithWarnings))
        run.apply(.init(id: running, status: .downloading))
        run.cancelWaiting([cancelled])
        XCTAssertEqual(run.page(0, in: .active).map(\.id), [running])
        XCTAssertEqual(run.page(0, in: .unfinished).map(\.id), [cancelled])
        run.finish()
        XCTAssertTrue(run.page(0, in: .active).isEmpty)
        XCTAssertTrue(run.page(0, in: .waiting).isEmpty)
        XCTAssertEqual(run.page(0, in: .unfinished).map(\.status), [.interrupted, .notStarted, .cancelled])
        run.clearCompleted(run.completedIDs)
        XCTAssertTrue(run.page(0, in: .completed).isEmpty)
        XCTAssertEqual(run.page(0, in: .heldOrSkipped).map(\.id), [held])
        XCTAssertEqual(run.page(0, in: .unfinished).map(\.id), [running, waiting, cancelled])
    }
}
