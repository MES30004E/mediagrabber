import XCTest
@testable import MediaGrabber

final class BatchPauseTests: XCTestCase {
    @MainActor
    func testResumeAtThePauseNotificationCannotLoseWakeup() async throws {
        let gate = BatchPause()
        let completed = expectation(description: "Inline resume releases dispatch")
        gate.pause()
        let dispatch = Task { @MainActor in
            try await gate.waitBeforeNextItem { gate.resume() }
            completed.fulfill()
        }
        defer { dispatch.cancel(); gate.resume() }
        await fulfillment(of: [completed], timeout: 2)
    }

    @MainActor
    func testNextItemWaitsForResume() async throws {
        let gate = BatchPause()
        gate.pause()
        let entered = expectation(description: "Dispatch reached the pause")
        var started = false
        let dispatch = Task { @MainActor in
            try await gate.waitBeforeNextItem { entered.fulfill() }
            started = true
        }
        defer { dispatch.cancel(); gate.resume() }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertFalse(started)
        gate.resume()
        try await dispatch.value
        XCTAssertTrue(started)
    }

    @MainActor
    func testStoppingAPausedBatchDoesNotRequireResume() async {
        let gate = BatchPause()
        gate.pause()
        let entered = expectation(description: "Dispatch reached the pause")
        let exited = expectation(description: "Cancelled dispatch exited without resume")
        let dispatch = Task { @MainActor in
            defer { exited.fulfill() }
            do {
                try await gate.waitBeforeNextItem { entered.fulfill() }
                XCTFail("Cancellation must not allow the next item to start")
            } catch is CancellationError {
                // Stop releases the pause without granting dispatch.
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
        defer { dispatch.cancel(); gate.resume() }
        await fulfillment(of: [entered], timeout: 2)
        dispatch.cancel()
        await fulfillment(of: [exited], timeout: 2)
    }

    @MainActor
    func testRecheckingACancelledItemDoesNotReleaseTheNextEligibleItem() async throws {
        let gate = BatchPause()
        let nextPaused = expectation(description: "The next eligible item stays paused")
        gate.pause()
        var firstEligible = true
        var nextStarted = false
        let dispatch = Task { @MainActor in
            try await gate.waitBeforeNextItem(whileEligible: { firstEligible }) {
                firstEligible = false
                gate.waitingItemsChanged()
            }
            try await gate.waitBeforeNextItem { nextPaused.fulfill() }
            nextStarted = true
        }
        defer { dispatch.cancel(); gate.resume() }
        await fulfillment(of: [nextPaused], timeout: 2)
        XCTAssertFalse(nextStarted)
        gate.resume()
        try await dispatch.value
        XCTAssertTrue(nextStarted)
    }

    @MainActor
    func testPauseCanBeWithdrawnBeforeBatchReachesBoundary() async throws {
        let gate = BatchPause()
        gate.pause()
        gate.resume()
        try await gate.waitBeforeNextItem { XCTFail("The pause was withdrawn") }
        gate.pause()
        let entered = expectation(description: "Dispatch reached the new pause")
        let dispatch = Task { @MainActor in
            try await gate.waitBeforeNextItem { entered.fulfill() }
        }
        defer { dispatch.cancel(); gate.resume() }
        await fulfillment(of: [entered], timeout: 2)
        gate.resume()
        try await dispatch.value
    }
}
