import Foundation

/// An in-memory suggestion, not a persisted request or authority to replay.
struct FreshReviewInput: Equatable, Sendable {
    var links: [String]
    var missingLinkCount = 0
    var duplicateLinkCount = 0
    /// Choices the user made for individual items, by content identity. They
    /// are offered again after a new analysis, never applied to other items.
    var choices: [String: TransferPreferences] = [:]

    /// The first matching row takes the choice; a repeated row is never
    /// downloaded, so it needs none.
    static func restored(_ choices: [String: TransferPreferences],
                         to rows: [(id: UUID, mediaIdentity: String?)]) -> [UUID: TransferPreferences] {
        var remaining = choices
        var restored: [UUID: TransferPreferences] = [:]
        for row in rows where !remaining.isEmpty {
            if let identity = TransferJournal.reviewedMediaIdentity(row.mediaIdentity),
               let choice = remaining.removeValue(forKey: identity), choice.areValid { restored[row.id] = choice }
        }
        return restored
    }
}
