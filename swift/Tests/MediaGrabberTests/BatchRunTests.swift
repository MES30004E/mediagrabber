import Foundation
import XCTest
@testable import MediaGrabber

final class BatchRunTests: XCTestCase {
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
}
