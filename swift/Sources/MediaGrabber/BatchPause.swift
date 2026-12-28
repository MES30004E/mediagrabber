import Foundation

/// Holds the next item in one live, sequential batch. Never suspends a worker
/// mid-transfer and never persists permission to resume after app exit.
@MainActor
final class BatchPause {
    private var paused = false
    private var waiter: (id: UUID, continuation: CheckedContinuation<Void, Never>)?

    func pause() { paused = true }

    func resume() {
        paused = false
        releaseWaiter()
    }

    func waitBeforeNextItem(onWait: @MainActor () -> Void) async throws {
        try Task.checkCancellation()
        while paused {
            let id = UUID()
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                guard paused else { return }
                // The scheduler has exactly one dispatch loop per batch.
                guard waiter == nil else { throw CancellationError() }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    // Install before notifying, so a synchronous Resume from
                    // the callback cannot lose the wake-up.
                    waiter = (id, continuation)
                    onWait()
                }
                try Task.checkCancellation()
            } onCancel: {
                Task { @MainActor in
                    if self.waiter?.id == id { self.releaseWaiter() }
                }
            }
        }
        try Task.checkCancellation()
    }

    private func releaseWaiter() {
        let continuation = waiter?.continuation
        waiter = nil
        continuation?.resume()
    }
}
