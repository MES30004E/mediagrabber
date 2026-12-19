import Foundation

/// Review suggestions only. Actual transfers must independently claim the
/// identity lease and revalidate evidence before reserving a destination.
struct ArchiveBatchReview: Equatable, Sendable {
    enum Decision: Equatable, Sendable {
        case ready, existing, held, repeated
    }
    private(set) var decisions: [Decision] = []
    var new = 0
    var existing = 0
    var missing = 0
    var unavailable = 0
    var uncertain = 0
    var active = 0
    var repeated = 0
    var unknownIdentity = 0

    var readyCount: Int { new + missing + unknownIdentity }

    var summary: String {
        "New: \(new) · Existing: \(existing) · Missing: \(missing) · Storage unavailable: \(unavailable)\n" +
        "Needs verification: \(uncertain) · Active: \(active) · Repeated: \(repeated) · Unknown identity: \(unknownIdentity)"
    }

    static func evaluate(_ identities: [String?], active: Set<String>,
                         inspect: (String) throws -> TransferJournal.Admission) throws -> Self {
        var result = Self()
        var seen = Set<String>()
        for identity in identities {
            try Task.checkCancellation()
            guard let key = TransferJournal.reviewedMediaIdentity(identity) else {
                result.unknownIdentity += 1; result.decisions.append(.ready); continue
            }
            guard seen.insert(key).inserted else {
                result.repeated += 1; result.decisions.append(.repeated); continue
            }
            if active.contains(key) { result.active += 1; result.decisions.append(.held); continue }
            switch try inspect(key) {
            case .new: result.new += 1; result.decisions.append(.ready)
            case .existing, .forced: result.existing += 1; result.decisions.append(.existing)
            case .missing: result.missing += 1; result.decisions.append(.ready)
            case .storageUnavailable: result.unavailable += 1; result.decisions.append(.held)
            case .needsVerification, .verificationBusy: result.uncertain += 1; result.decisions.append(.held)
            case .active: result.active += 1; result.decisions.append(.held)
            }
        }
        return result
    }
}
