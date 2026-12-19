import Foundation
import MorganBackendClient

actor TransferStop {
    enum Result { case notReady, requested, retry, finished, unavailable }
    private let owner: BackendClient
    private var target: (job: UUID, revision: Int)?
    private var isFinished = false

    init(owner: BackendClient) { self.owner = owner }

    func observe(_ message: BackendMessage) {
        guard !isFinished, let job = message.jobID, let revision = message.jobRevision else { return }
        if let target, target.job != job || target.revision >= revision { return }
        target = (job, revision)
    }

    func finish() {
        isFinished = true
        target = nil
    }

    func request() async -> Result {
        guard !isFinished else { return .finished }
        guard let target else { return .notReady }
        do {
            _ = try await owner.send(.cancelJob(CancelJobPayload(expectedJobRevision: target.revision)),
                                     jobID: target.job)
            return .requested
        } catch BackendError.operationFailed("state.conflict") {
            return isFinished ? .finished : .retry
        } catch BackendError.operationFailed("operation.not_active") {
            return .finished
        } catch {
            return isFinished ? .finished : .unavailable
        }
    }
}
