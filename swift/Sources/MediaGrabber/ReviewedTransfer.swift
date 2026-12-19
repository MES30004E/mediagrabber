import Foundation
import MorganBackendClient

/// Proof of one reviewed transfer for an already reserved destination.
/// This does not grant durable queue admission or overwrite permission.
enum ReviewedTransfer {
    static func one(
        selection: PreviewState, sourceID: UUID, preview: ReviewedPreview, owner: BackendClient,
        destination: TransferDestination, journal: TransferJournal,
        stop: TransferStop? = nil,
        timeoutNanoseconds: UInt64 = 300_000_000_000,
        progress: @escaping @MainActor @Sendable (TransferProgressSnapshot) -> Void = { _ in }
    ) async throws -> DownloadCompleted {
        guard preview.state.stage == .ready,
              selection.completedRequestID == preview.requestID,
              selection.selected == [sourceID],
              let item = preview.state.rows.first(where: { $0.sourceID == sourceID }) else { throw BackendError.malformedFrame }
        try destination.validateEmpty()
        let identity = item.mediaIdentity.flatMap {
            $0.range(of: #"\Av1:youtube:[A-Za-z0-9_-]{11}\z"#, options: .regularExpression) != nil ? $0 : nil
        }
        let record = try await journal.begin(destination: destination, mediaIdentity: identity)
        do {
            try Task.checkCancellation()
            let result = try await submit(sourceID: sourceID, preview: preview, owner: owner,
                                    destination: destination,
                                    stop: stop, timeoutNanoseconds: timeoutNanoseconds, progress: progress)
            await stop?.finish()
            try destination.validateOutputs(result.finalFiles)
            let evidence = identity == nil ? nil : destination.captureEvidence(for: result.finalFiles)
            try destination.validateOutputs(result.finalFiles)
            try await journal.complete(record, files: result.finalFiles, fileEvidence: evidence)
            return result
        } catch {
            await stop?.finish()
            await journal.stopTracking(record)
            throw error
        }
    }

    private static func submit(
        sourceID: UUID, preview: ReviewedPreview, owner: BackendClient,
        destination: TransferDestination,
        stop: TransferStop?,
        timeoutNanoseconds: UInt64,
        progress: @escaping @MainActor @Sendable (TransferProgressSnapshot) -> Void
    ) async throws -> DownloadCompleted {
        var options = DownloadOptions(downloadDir: destination.directory.path)
        options.destinationDevice = destination.workerDevice
        options.destinationInode = destination.workerInode
        let transferOptions = options
        let request = UUID()
        return try await withThrowingTaskGroup(of: DownloadCompleted?.self) { group in
            group.addTask {
                let reply = try await owner.send(.enqueue(EnqueuePayload(
                    analysisRequestID: preview.requestID, sourceIDs: [sourceID], options: transferOptions
                )), requestID: request)
                if let error = reply.operationError { throw error }
                return nil
            }
            group.addTask {
                var latest: TransferProgressSnapshot?
                var lastPublished: UInt64 = 0
                for try await message in owner.events {
                    guard message.requestID == request, message.sourceID == sourceID else { continue }
                    await stop?.observe(message)
                    switch message.payload {
                    case .progress(let value):
                        let next = TransferProgressSnapshot(value)
                        let now = DispatchTime.now().uptimeNanoseconds
                        if next != latest && (next.stage != latest?.stage || now - lastPublished >= 200_000_000) {
                            latest = next
                            lastPublished = now
                            await progress(next)
                        }
                    case .downloadCompleted(let value): return value
                    case .jobCancelled: throw BackendError.cancelled
                    case .failure:
                        if message.eventType == .downloadFailed {
                            throw message.operationError ?? BackendError.malformedFrame
                        }
                    default: break
                    }
                }
                throw BackendError.workerEOF
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw BackendError.timeout
            }
            var acknowledged = false
            var finished: DownloadCompleted?
            for try await result in group {
                if let result { finished = result } else { acknowledged = true }
                if acknowledged, let finished {
                    group.cancelAll()
                    return finished
                }
            }
            throw BackendError.malformedFrame
        }
    }
}
