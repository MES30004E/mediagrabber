import Foundation

/// Durable progress only. No source URLs, session IDs, or replay authority.
struct BatchReceipt: Codable, Sendable {
    enum State: String, Codable, Sendable { case running, finished, interrupted }
    let id: UUID
    let started: Date
    let selectedCount: Int
    var state: State = .running
    var result = ReviewedTransfer.BatchResult()

    var summary: String {
        "\(result.summary); \(selectedCount - result.accountedFor) not completed."
    }

    var valid: Bool {
        (2...PreviewState.maximumPreviewRows).contains(selectedCount) &&
        [result.completed, result.warnings, result.existing, result.held, result.repeated].allSatisfy {
            (0...selectedCount).contains($0)
        } && result.warnings <= result.completed && result.accountedFor <= selectedCount
    }
}
