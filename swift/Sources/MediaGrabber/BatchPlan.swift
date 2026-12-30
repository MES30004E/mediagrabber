import Foundation

/// The confirmed items of one batch, in review order, so History can name the
/// ones that were never attempted. It holds validated content identities only:
/// no URLs, titles, options, sign-in or permission to start a transfer.
struct BatchPlan: Codable, Equatable, Sendable {
    let id: UUID
    /// Nil marks an item whose link cannot be rebuilt from its identity.
    let identities: [String?]

    init(id: UUID, identities: [String?]) {
        self.id = id
        self.identities = identities.map(TransferJournal.reviewedMediaIdentity)
    }

    var valid: Bool {
        identities.count <= PreviewState.maximumPreviewRows &&
            identities.allSatisfy { $0 == nil || TransferJournal.reviewedMediaIdentity($0) != nil }
    }
}
