import Foundation
import MorganBackendClient

/// Valid only during the owner's scoped operation. IDs are never copied into
/// durable history or reused after the worker is closed.
struct ReviewedPreview {
    let state: PreviewState
    let requestID: UUID
    var mediaToolsPresent: [String: Bool]? = nil
    var supportsInspection = false

    func inspect(_ source: UUID, using owner: BackendClient) async throws -> InspectedMedia {
        guard supportsInspection, state.stage == .ready, state.item(withID: source) != nil else {
            throw BackendError.invalidLifecycle
        }
        let id = UUID()
        do {
            let message = try await owner.send(.inspect(.init(analysisRequestID: requestID, sourceID: source)), requestID: id)
            guard case .response(let response) = message.payload,
                  case .some(.inspection(let result)) = response.result else { throw BackendError.malformedFrame }
            try Task.checkCancellation()
            return result
        } catch {
            if Task.isCancelled || (error as? BackendError) == .timeout {
                Task.detached { _ = try? await owner.send(.cancelAnalysis(.init(targetRequestID: id))) }
            }
            throw error
        }
    }
}

struct PreviewService {
    let configuration: WorkerConfiguration
    var analysisConfiguration: AnalysisConfiguration = Self.publicAnalysis()

    private static func publicAnalysis() -> AnalysisConfiguration {
        var config = AnalysisConfiguration()
        config.authenticationMode = "None"
        return config
    }

    func using(_ route: ProxyConfiguration, authentication: NativeAuthentication? = nil) -> Self {
        var copy = self
        copy.analysisConfiguration.proxy = route
        if let authentication { authentication.apply(to: &copy.analysisConfiguration) }
        return copy
    }

    func analyse(_ inputs: [String],
                 discovered: @escaping @MainActor @Sendable (Int) -> Void = { _ in }) async throws -> PreviewState {
        try await withReviewedPreview(inputs, discovered: discovered) { preview, _ in preview.state }
    }

    /// Explicit offline smoke for the configured worker. No analysis input,
    /// proxy settings, cookie paths, or browser credentials are sent.
    func checkRuntime() async throws -> Capabilities {
        try await withWorker { capabilities, client in
            _ = try await client.send(.ping)
            return capabilities
        }
    }

    /// Lists installed browsers and profile names. No cookie store is opened.
    func browserSources() async throws -> [BrowserSources.Browser] {
        try await withWorker { capabilities, client in
            guard capabilities.capabilities.contains(CommandType.authSources.rawValue) else { throw BackendError.invalidLifecycle }
            let message = try await client.send(.authSources)
            guard case .response(let response) = message.payload,
                  case .some(.browsers(let sources)) = response.result else { throw BackendError.malformedFrame }
            return sources.browsers
        }
    }

    /// Asks YouTube whether the configured sign-in works, over the configured route.
    func checkSignIn() async throws -> SignInStatus {
        let config = analysisConfiguration
        return try await withWorker { capabilities, client in
            guard capabilities.capabilities.contains(CommandType.authCheck.rawValue) else { throw BackendError.invalidLifecycle }
            let message = try await client.send(.authCheck(.init(config: config)))
            guard case .response(let response) = message.payload,
                  case .some(.signIn(let result)) = response.result else { throw BackendError.malformedFrame }
            return SignInStatus(workerValue: result.state)
        }
    }

    private func withWorker<Result: Sendable>(
        _ operation: @escaping @Sendable (Capabilities, BackendClient) async throws -> Result
    ) async throws -> Result {
        let client = BackendClient()
        return try await withTaskCancellationHandler {
            do {
                let capabilities = try await client.start(configuration)
                try Task.checkCancellation()
                let result = try await operation(capabilities, client)
                try await client.shutdown()
                return result
            } catch {
                await client.abortAndWaitForExit()
                throw error
            }
        } onCancel: {
            Task { await client.abort() }
        }
    }

    /// Consumers that need to act on source IDs must do it in this scope,
    /// after the matching completion, before this worker is shut down.
    func withReviewedPreview<Result>(
        _ inputs: [String],
        inactivityNanoseconds: UInt64 = 180_000_000_000,
        discovered: @escaping @MainActor @Sendable (Int) -> Void = { _ in },
        perform: (ReviewedPreview, BackendClient) async throws -> Result
    ) async throws -> Result {
        if let issue = PreviewState.inputIssue(inputs) { throw issue }
        let client = BackendClient()
        let config = analysisConfiguration
        return try await withTaskCancellationHandler {
            do {
                let capabilities = try await client.start(configuration)
                try Task.checkCancellation()
                if let issue = PreviewState.inputIssue(inputs, limit: capabilities.maxAnalysisInputs) { throw issue }
                let id = UUID()
                let activity = ReviewedTransfer.Activity()
                let result = try await withThrowingTaskGroup(of: PreviewState?.self) { group in
                    group.addTask {
                        let response = try await client.send(.analyse(AnalysePayload(inputs: inputs, config: config)), requestID: id)
                        if let error = response.operationError { throw error }
                        return nil
                    }
                    group.addTask {
                        var preview = PreviewState()
                        var published = 0
                        var received = 0
                        var lastPublished: UInt64 = 0
                        preview.begin(id, maximumRows: capabilities.maxSessionItems)
                        for try await message in client.events {
                            preview.accept(message)
                            if preview.stage != .analysing { return preview }
                            let count = preview.discoveredCount
                            if count > received {
                                received = count
                                await activity.observe(stage: "analysis", bytes: Int64(count), fragment: nil)
                            }
                            let now = DispatchTime.now().uptimeNanoseconds
                            if count > published && (published == 0 || now - lastPublished >= 300_000_000) {
                                published = count
                                lastPublished = now
                                await discovered(count)
                            }
                        }
                        throw BackendError.workerEOF
                    }
                    group.addTask {
                        try await activity.waitForTimeout(idleLimit: inactivityNanoseconds)
                        throw BackendError.timeout
                    }
                    var result: PreviewState?
                    var acknowledged = false
                    for try await value in group {
                        if let value { result = value }
                        else { acknowledged = true }
                        if acknowledged, let result {
                            group.cancelAll()
                            return result
                        }
                    }
                    throw BackendError.malformedFrame
                }
                try Task.checkCancellation()
                let value = try await perform(ReviewedPreview(state: result, requestID: id,
                    mediaToolsPresent: capabilities.mediaToolsPresent,
                    supportsInspection: capabilities.capabilities.contains(CommandType.inspect.rawValue)), client)
                try await client.shutdown()
                return value
            } catch {
                if !Task.isCancelled, (error as? BackendError) == .cancelled {
                    do { try await client.shutdown() }
                    catch { await client.abortAndWaitForExit() }
                    throw error
                }
                await client.abortAndWaitForExit()
                throw error
            }
        } onCancel: {
            Task { await client.abort() }
        }
    }
}
