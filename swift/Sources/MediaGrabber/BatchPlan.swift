import Foundation

/// The confirmed items of one batch, in review order, so History can name the
/// ones that were never attempted. It holds validated content identities and the
/// choices made for individual items: no URLs, titles, sign-in or permission to
/// start a transfer.
struct BatchPlan: Codable, Equatable, Sendable {
    let id: UUID
    /// Nil marks an item whose link cannot be rebuilt from its identity.
    let identities: [String?]
    /// Per-item choices by content identity. Absent in older plans.
    let choices: [String: TransferPreferences]?

    init(id: UUID, identities: [String?], choices: [String: TransferPreferences] = [:]) {
        self.id = id
        self.identities = identities.map(TransferJournal.reviewedMediaIdentity)
        let known = Set(self.identities.compactMap { $0 })
        let kept = choices.filter { known.contains($0.key) && $0.value.areValid }
        self.choices = kept.isEmpty ? nil : kept
    }

    var valid: Bool {
        identities.count <= PreviewState.maximumPreviewRows &&
            identities.allSatisfy { $0 == nil || TransferJournal.reviewedMediaIdentity($0) != nil } &&
            (choices ?? [:]).allSatisfy { identities.contains($0.key) && $0.value.areValid }
    }
}
