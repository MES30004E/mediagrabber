import Foundation
import MorganBackendClient

/// Proof of one reviewed transfer with an archive-checked destination.
/// This does not grant durable queue admission or overwrite permission.
enum ReviewedTransfer {
    struct Held: Error { let reason: TransferJournal.Admission }
    enum PreparationFailure: Error { case mediaToolsUnavailable }
    private struct SettledFailure: Error, Sendable {
        let error: BackendError
    }
    private struct OutcomeRecordingFailure: Error, Sendable {}
    struct ConfirmedBatch: Equatable, Sendable {
        let request: UUID
        let sources: [UUID]
        let review: ArchiveBatchReview
    }
    struct BatchResult: Codable, Equatable, Sendable {
        var completed = 0
        var warnings = 0
        var existing = 0
        var held = 0
        var repeated = 0
        // Preserve decoding of older receipts that only stored the original counts.
        var failed: Int? = nil
        // A subset of held items, never added again to accountedFor.
        var deferredChecks: Int? = nil
        var cancelled: Int? = nil

        var accountedFor: Int { completed + existing + held + repeated + (failed ?? 0) + (cancelled ?? 0) }
        var summary: String {
            "\(completed) downloaded (\(warnings) with warnings), \(existing) existing, \(held) held, \(repeated) repeated" +
            ((failed ?? 0) == 0 ? "" : ", \(failed ?? 0) failed") +
            ((cancelled ?? 0) == 0 ? "" : ", \(cancelled ?? 0) cancelled") +
            ((deferredChecks ?? 0) == 0 ? "" : "; \(deferredChecks ?? 0) held pending a file check")
        }
    }
    struct BatchInterrupted: Error, Sendable {
        let result: BatchResult
        let selectedCount: Int
        let cancelled: Bool
        var needsAuthentication = false
        var timedOut = false
        var destinationChanged = false

        var message: String {
            let state = cancelled ? "Batch stopped" : "Batch interrupted"
            let recovery: String
            if needsAuthentication {
                recovery = " Reconnect your session or choose another authorized method under Authentication, then analyse again."
            } else if destinationChanged {
                recovery = " The download folder changed or became unavailable. Reconnect the original drive or choose another folder."
            } else {
                recovery = timedOut ? " A transfer stopped reporting progress." : ""
            }
            return "\(state): \(result.summary); \(selectedCount - result.accountedFor) not completed. Files were kept; see History.\(recovery)"
        }
    }
    struct BatchProgress: Equatable, Sendable {
        let selected: Int
        let result: BatchResult

        var remaining: Int { max(0, selected - result.accountedFor) }
        var label: String { "\(result.summary) · \(remaining) remaining" }
    }
    private enum Submission: Sendable {
        case accepted(JobIdentity)
        case completed(DownloadCompleted, job: UUID, attempt: UUID)
        case failed(BackendError, job: UUID, attempt: UUID)
    }

    /// A live transfer may legitimately take much longer than the request
    /// watchdog. Only observable work extends the deadline; repeated progress
    /// with the same stage and counters does not keep a hung worker alive.
    actor Activity {
        private var last: UInt64
        private var stage: String?
        private var bytes: Int64 = 0
        private var fragment: Double = 0

        init(now: UInt64 = DispatchTime.now().uptimeNanoseconds) { last = now }

        func observe(stage: String, bytes: Int64, fragment: Double?, now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            let position = fragment.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
            guard stage != self.stage || bytes > self.bytes || position > self.fragment else { return }
            if stage != self.stage {
                self.stage = stage
                self.bytes = bytes
                self.fragment = position
            } else {
                self.bytes = max(bytes, self.bytes)
                self.fragment = max(position, self.fragment)
            }
            last = max(last, now)
        }

        func timeRemaining(idleLimit: UInt64, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> UInt64 {
            let elapsed = now >= last ? now - last : 0
            return elapsed >= idleLimit ? 0 : idleLimit - elapsed
        }

        func waitForTimeout(idleLimit: UInt64) async throws {
            while true {
                try Task.checkCancellation()
                let remaining = timeRemaining(idleLimit: idleLimit)
                guard remaining > 0 else { throw BackendError.timeout }
                try await Task.sleep(nanoseconds: remaining)
            }
        }
    }

    /// A scoped sequence, not a durable queue. Each item uses the same
    /// reservation, file checks and cancellation ownership as a single item.
    static func batch(
        selection: PreviewState, preview: ReviewedPreview, owner: BackendClient,
        parent: URL, journal: TransferJournal, confirmed: ConfirmedBatch, preferences: TransferPreferences = .init(),
        overrides: [UUID: TransferPreferences] = [:],
        forceVerified: Bool = false,
        confirmedParent: TransferDestination.ConfirmedParent? = nil,
        pause: BatchPause? = nil,
        run: BatchRun? = nil,
        batchPaused: @escaping @MainActor @Sendable () -> Void = {},
        itemStarted: @escaping @MainActor @Sendable (Int, Int, TransferStop) -> Void = { _, _, _ in },
        itemUpdated: @escaping @MainActor @Sendable (BatchRun.Update) -> Void = { _ in },
        batchProgress: @escaping @MainActor @Sendable (BatchProgress) -> Void = { _ in },
        progress: @escaping @MainActor @Sendable (TransferProgressSnapshot) -> Void = { _ in }
    ) async throws -> BatchResult {
        let selected = selection.selected
        guard preview.state.stage == .ready, selection.completedRequestID == preview.requestID,
              selected.count > 1 else { throw BackendError.malformedFrame }
        let rows = preview.state.tableRows.filter { selected.contains($0.id) }
        guard rows.count == selected.count, confirmed.request == preview.requestID,
              confirmed.sources == rows.map(\.id), confirmed.review.decisions.count == rows.count,
              Set(overrides.keys).isSubset(of: selected), preferences.areValid, !preferences.hasItemStreamOverride,
              overrides.values.allSatisfy(\.areValid) else {
            throw BackendError.malformedFrame
        }
        guard !zip(rows, confirmed.review.decisions).contains(where: { row, decision in
            decision.permitsDownload(forceVerified: forceVerified) &&
                (overrides[row.id] ?? preferences).requiresUnavailableMediaTools(preview.mediaToolsPresent)
        }) else { throw PreparationFailure.mediaToolsUnavailable }
        var result = BatchResult()
        if Task.isCancelled { throw BatchInterrupted(result: result, selectedCount: rows.count, cancelled: true) }
        let boundParent = try confirmedParent ?? TransferDestination.confirmParent(parent)
        result.existing = forceVerified ? 0 : confirmed.review.existing
        result.held = confirmed.review.unavailable + confirmed.review.uncertain + confirmed.review.active + confirmed.review.deferred
        if confirmed.review.deferred > 0 { result.deferredChecks = confirmed.review.deferred }
        result.repeated = confirmed.review.repeated
        let eligible = zip(rows, confirmed.review.decisions).filter { _, decision in
            decision.permitsDownload(forceVerified: forceVerified)
        }
        let receipt = try await journal.beginBatchReceipt(selectedCount: rows.count, result: result,
                                                          planned: eligible.map { $0.0.item.mediaIdentity },
                                                          choices: savedChoices(eligible.map(\.0), overrides: overrides))
        await batchProgress(.init(selected: rows.count, result: result))
        var eligibleCount = eligible.count
        for (row, decision) in eligible {
            let priorResult = result
            do {
                try await pause?.waitBeforeNextItem(whileEligible: { run?.isWaiting(row.id) ?? true }, onWait: batchPaused)
                try Task.checkCancellation()
                let disposition = await run?.beginChecking(row.id)
                if disposition != .cancelled {
                    await itemUpdated(.init(id: row.id, status: .checking))
                    let stop = TransferStop(owner: owner)
                    let nextDownload = result.completed + (result.failed ?? 0) + 1
                    let currentTotal = eligibleCount - (await run?.cancelledCount ?? 0)
                    let output = try await transfer(row.item, preview: preview, owner: owner, parent: parent,
                        journal: journal, force: forceVerified && decision == .existing,
                        preferences: overrides[row.id] ?? preferences, confirmedParent: boundParent,
                        stop: stop, timeoutNanoseconds: 300_000_000_000, continueOnSettledFailure: true, batchID: receipt,
                        started: { _ in
                            itemUpdated(.init(id: row.id, status: .downloading))
                            itemStarted(nextDownload, currentTotal, stop)
                        }, progress: progress)
                    result.completed += 1
                    if !output.warnings.isEmpty { result.warnings += 1 }
                    await itemUpdated(.init(id: row.id, status: output.warnings.isEmpty ? .completed : .completedWithWarnings))
                }
            } catch let held as Held {
                eligibleCount -= 1
                if held.reason == .existing { result.existing += 1 }
                else { result.held += 1 }
                await itemUpdated(.init(id: row.id, status: held.reason == .existing ? .existing : .held))
            } catch is SettledFailure {
                result.failed = (result.failed ?? 0) + 1
                await itemUpdated(.init(id: row.id, status: .failed))
            } catch {
                if let count = await run?.cancelledCount, count > 0 { result.cancelled = count }
                let cancelled = Task.isCancelled || error is CancellationError || (error as? BackendError) == .cancelled
                let needsAuthentication = (error as? BackendError) == .authenticationRequired
                let timedOut = !cancelled && (error as? BackendError) == .timeout
                let interruption: BatchReceipt.Interruption = cancelled ? .stopped :
                    (error is OutcomeRecordingFailure ? .recording :
                        (needsAuthentication ? .authentication : (timedOut ? .inactivity : .transfer)))
                try? await journal.updateBatchReceipt(receipt, result: result, state: .interrupted, interruption: interruption)
                throw BatchInterrupted(result: result, selectedCount: rows.count,
                    cancelled: cancelled, needsAuthentication: needsAuthentication, timedOut: timedOut,
                    destinationChanged: !cancelled && destinationUnavailable(error))
            }
            if let count = await run?.cancelledCount, count > 0 { result.cancelled = count }
            if result != priorResult {
                do { try await journal.updateBatchReceipt(receipt, result: result) }
                catch {
                    try? await journal.updateBatchReceipt(receipt, result: result, state: .interrupted, interruption: .recording)
                    throw BatchInterrupted(result: result, selectedCount: rows.count, cancelled: false)
                }
                await batchProgress(.init(selected: rows.count, result: result))
            }
            // A single confirmation can cancel every remaining row. Their
            // count is already saved; avoid a receipt rewrite for each one.
            if result.accountedFor == rows.count { break }
        }
        if Task.isCancelled {
            try? await journal.updateBatchReceipt(receipt, result: result, state: .interrupted, interruption: .stopped)
            throw BatchInterrupted(result: result, selectedCount: rows.count, cancelled: true)
        }
        try await journal.updateBatchReceipt(receipt, result: result, state: .finished)
        return result
    }

    /// Choices for items that can be found again by their content identity.
    static func savedChoices(_ rows: [PreviewRow], overrides: [UUID: TransferPreferences]) -> [String: TransferPreferences] {
        Dictionary(rows.compactMap { row in
            guard let choice = overrides[row.id],
                  let identity = TransferJournal.reviewedMediaIdentity(row.item.mediaIdentity) else { return nil }
            return (identity, choice)
        }, uniquingKeysWith: { first, _ in first })
    }

    static func destinationUnavailable(_ error: Error) -> Bool {
        guard let failure = error as? TransferDestination.Failure else { return false }
        switch failure {
        case .invalidParent, .storageUnavailable, .replaced: return true
        default: return false
        }
    }

    static func one(
        selection: PreviewState, sourceID: UUID, preview: ReviewedPreview, owner: BackendClient,
        parent: URL, journal: TransferJournal, force: Bool = false, preferences: TransferPreferences = .init(),
        confirmedParent: TransferDestination.ConfirmedParent? = nil,
        stop: TransferStop? = nil,
        timeoutNanoseconds: UInt64 = 300_000_000_000,
        started: @escaping @MainActor @Sendable (TransferJournal.Admission) -> Void = { _ in },
        progress: @escaping @MainActor @Sendable (TransferProgressSnapshot) -> Void = { _ in }
    ) async throws -> DownloadCompleted {
        guard preview.state.stage == .ready,
              selection.completedRequestID == preview.requestID,
              selection.selected == [sourceID],
              let item = preview.state.item(withID: sourceID) else { throw BackendError.malformedFrame }
        return try await transfer(item, preview: preview, owner: owner, parent: parent, journal: journal,
                                  force: force, preferences: preferences, confirmedParent: confirmedParent, stop: stop,
                                  timeoutNanoseconds: timeoutNanoseconds, started: started, progress: progress)
    }

    private static func transfer(
        _ item: MorganBackendClient.MediaItem, preview: ReviewedPreview, owner: BackendClient,
        parent: URL, journal: TransferJournal, force: Bool, preferences: TransferPreferences,
        confirmedParent: TransferDestination.ConfirmedParent?,
        stop: TransferStop?, timeoutNanoseconds: UInt64,
        continueOnSettledFailure: Bool = false, batchID: UUID? = nil,
        started: @escaping @MainActor @Sendable (TransferJournal.Admission) -> Void,
        progress: @escaping @MainActor @Sendable (TransferProgressSnapshot) -> Void
    ) async throws -> DownloadCompleted {
        guard preferences.areValid else { throw BackendError.malformedFrame }
        guard !preferences.requiresUnavailableMediaTools(preview.mediaToolsPresent) else {
            throw PreparationFailure.mediaToolsUnavailable
        }
        let identity = TransferJournal.reviewedMediaIdentity(item.mediaIdentity)
        let admission: TransferJournal.Admission
        let destination: TransferDestination
        let record: UUID
        switch try await journal.prepare(in: parent, mediaIdentity: identity, force: force, reviewedTitle: item.title,
                                         confirmedParent: confirmedParent, batchID: batchID) {
        case .held(let reason): throw Held(reason: reason)
        case .reserved(let decision, let reserved, let id):
            (admission, destination, record) = (decision, reserved, id)
        }
        do {
            try Task.checkCancellation()
            try destination.validateEmpty()
            await started(admission)
            try Task.checkCancellation()
            let result = try await submit(sourceID: item.sourceID, preview: preview, owner: owner,
                                    destination: destination, preferences: preferences,
                                    stop: stop, timeoutNanoseconds: timeoutNanoseconds, progress: progress)
            await stop?.finish()
            let files = destination.reportedOutputs(result.output.finalFiles)
            try destination.validateOutputs(files)
            // A stable extractor ID is needed for duplicate admission, not
            // for proving that this attempt still has its own output files.
            let evidence = destination.captureEvidence(for: files)
            try destination.validateOutputs(files)
            try await journal.complete(record, files: files, fileEvidence: evidence, archiveAttempt: result.attempt)
            return result.output
        } catch let failure as SettledFailure {
            await stop?.finish()
            let mayContinue = continueOnSettledFailure && !Task.isCancelled &&
                (failure.error == .operationFailed("download.failed") ||
                 failure.error == .operationFailed("download.audio_language_unavailable") ||
                 failure.error == .operationFailed("download.stream_unavailable"))
            if !mayContinue { await owner.abortAndWaitForExit() }
            do {
                try await journal.fail(record, kind: failure.error == .authenticationRequired ? .authentication : .download)
            } catch {
                if mayContinue { await owner.abortAndWaitForExit() }
                await journal.stopTracking(record)
                throw OutcomeRecordingFailure()
            }
            if mayContinue { throw failure }
            throw failure.error
        } catch {
            await stop?.finish()
            // A timeout, malformed terminal reply, or cancelled Swift task
            // does not prove the subprocess has stopped writing. Keep the
            // identity and attempt leases until the owning worker has exited.
            if !Task.isCancelled, (error as? BackendError) == .cancelled {
                do { try await owner.shutdown() }
                catch { await owner.abortAndWaitForExit() }
            } else {
                await owner.abortAndWaitForExit()
            }
            await journal.stopTracking(record)
            throw error
        }
    }

    private static func submit(
        sourceID: UUID, preview: ReviewedPreview, owner: BackendClient,
        destination: TransferDestination, preferences: TransferPreferences,
        stop: TransferStop?,
        timeoutNanoseconds: UInt64,
        progress: @escaping @MainActor @Sendable (TransferProgressSnapshot) -> Void
    ) async throws -> (output: DownloadCompleted, attempt: UUID) {
        var options = preferences.options(downloadDir: destination.directory.path)
        options.destinationDevice = destination.workerDevice
        options.destinationInode = destination.workerInode
        let transferOptions = options
        let request = UUID()
        let activity = Activity()
        return try await withThrowingTaskGroup(of: Submission.self) { group in
            group.addTask {
                let reply = try await owner.send(.enqueue(EnqueuePayload(
                    analysisRequestID: preview.requestID, sourceIDs: [sourceID], options: transferOptions
                )), requestID: request)
                if let error = reply.operationError { throw error }
                guard case .response(let response) = reply.payload,
                      case .some(.jobs(let accepted)) = response.result,
                      accepted.jobs.count == 1, let job = accepted.jobs.first,
                      job.sourceID == sourceID else { throw BackendError.malformedFrame }
                return .accepted(job)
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
                        await activity.observe(stage: next.stage, bytes: next.downloadedBytes, fragment: value.fragmentIndex)
                        let now = DispatchTime.now().uptimeNanoseconds
                        if next != latest && (next.stage != latest?.stage || now - lastPublished >= 200_000_000) {
                            latest = next
                            lastPublished = now
                            await progress(next)
                        }
                    case .downloadCompleted(let value):
                        guard let job = message.jobID, let attempt = message.attemptID else { throw BackendError.malformedFrame }
                        return .completed(value, job: job, attempt: attempt)
                    case .jobCancelled: throw BackendError.cancelled
                    case .failure:
                        if message.eventType == .downloadFailed {
                            guard let error = message.operationError, let job = message.jobID,
                                  let attempt = message.attemptID else { throw BackendError.malformedFrame }
                            return .failed(error, job: job, attempt: attempt)
                        }
                    default: break
                    }
                }
                throw BackendError.workerEOF
            }
            group.addTask {
                try await activity.waitForTimeout(idleLimit: timeoutNanoseconds)
                throw BackendError.timeout
            }
            var acknowledged: JobIdentity?
            var finished: Submission?
            for try await result in group {
                switch result {
                case .accepted(let job): acknowledged = job
                case .completed, .failed: finished = result
                }
                if let acknowledged, let finished {
                    group.cancelAll()
                    switch finished {
                    case .completed(let output, let job, let attempt):
                        guard acknowledged.jobID == job, acknowledged.attemptID == attempt else { throw BackendError.correlationFailure }
                        return (output, attempt)
                    case .failed(let error, let job, let attempt):
                        guard acknowledged.jobID == job, acknowledged.attemptID == attempt else { throw BackendError.correlationFailure }
                        throw SettledFailure(error: error)
                    case .accepted: throw BackendError.malformedFrame
                    }
                }
            }
            throw BackendError.malformedFrame
        }
    }
}
