import Foundation

/// Durable progress only. No source URLs, session IDs, or replay authority.
/// `BatchPlan` separately names the confirmed items by content identity.
struct BatchReceipt: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case running, finished, interrupted }
    enum Interruption: String, Codable, Sendable { case stopped, authentication, recording, transfer, appClosed, inactivity }
    let id: UUID
    let started: Date
    let selectedCount: Int
    var state: State = .running
    var result = ReviewedTransfer.BatchResult()
    var interruption: Interruption? = nil

    var summary: String {
        let counts = "\(result.summary); \(selectedCount - result.accountedFor) not completed."
        guard state == .interrupted else { return counts }
        let detail: String
        switch interruption {
        case .stopped: detail = "Stopped by request."
        case .authentication: detail = "Sign-in is required before trying again."
        case .recording: detail = "The last transfer could not be recorded. Check History and the destination."
        case .transfer: detail = "A transfer did not finish."
        case .appClosed: detail = "The app exited before recording a final result."
        case .inactivity: detail = "A transfer stopped reporting progress."
        case nil: detail = "No final result was recorded."
        }
        return "\(counts) \(detail) This batch won’t resume automatically."
    }

    var valid: Bool {
        (2...PreviewState.maximumPreviewRows).contains(selectedCount) &&
        [result.completed, result.warnings, result.existing, result.held, result.repeated,
         result.failed ?? 0, result.cancelled ?? 0].allSatisfy {
            (0...selectedCount).contains($0)
        } && (0...max(0, result.held)).contains(result.deferredChecks ?? 0) &&
        result.warnings <= result.completed && result.accountedFor <= selectedCount &&
        (interruption == nil || state == .interrupted) &&
        (state != .finished || result.accountedFor == selectedCount)
    }
}
