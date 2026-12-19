import Foundation
import MorganBackendClient

struct PreviewService {
    let configuration: WorkerConfiguration
    var analysisConfiguration: AnalysisConfiguration = Self.publicAnalysis()

    private static func publicAnalysis() -> AnalysisConfiguration {
        var config = AnalysisConfiguration()
        config.authenticationMode = "None"
        return config
    }

    func analyse(_ inputs: [String]) async throws -> PreviewState {
        let client = BackendClient()
        let config = analysisConfiguration
        return try await withTaskCancellationHandler {
            do {
                _ = try await client.start(configuration)
                try Task.checkCancellation()
                let id = UUID()
                let result = try await withThrowingTaskGroup(of: PreviewState?.self) { group in
                    group.addTask {
                        let response = try await client.send(.analyse(AnalysePayload(inputs: inputs, config: config)), requestID: id)
                        if let error = response.operationError { throw error }
                        return nil
                    }
                    group.addTask {
                        var preview = PreviewState()
                        preview.begin(id)
                        for try await message in client.events {
                            preview.accept(message)
                            if preview.stage != .analysing { return preview }
                        }
                        throw BackendError.workerEOF
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: 180_000_000_000)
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
                try await client.shutdown()
                return result
            } catch {
                await client.abort()
                throw error
            }
        } onCancel: {
            Task { await client.abort() }
        }
    }
}
