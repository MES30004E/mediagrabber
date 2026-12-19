import Foundation

/// Review suggestions only. Actual transfers must independently claim the
/// identity lease and revalidate evidence before reserving a destination.
struct ArchiveBatchReview: Equatable, Sendable {
    enum Decision: Equatable, Sendable {
        case ready, existing, held, repeated, deferred
    }
    private(set) var decisions: [Decision] = []
    private(set) var labels: [String] = []
    var new = 0
    var existing = 0
    var missing = 0
    var unavailable = 0
    var uncertain = 0
    var active = 0
    var repeated = 0
    var unknownIdentity = 0
    private(set) var deferred = 0

    var readyCount: Int { new + missing + unknownIdentity }
    var actionSummary: String {
        let held = unavailable + uncertain + active + deferred
        return "\(readyCount) ready · \(existing + repeated) skipped · \(held) held"
    }

    var guidance: [String] {
        var messages: [String] = []
        if missing > 0 { messages.append("Missing files are eligible to download again. To recover a moved file instead, locate it from History.") }
        if unavailable > 0 { messages.append("Items on unavailable storage will wait. Reconnect the original drive and check again.") }
        if uncertain > 0 { messages.append("Items that couldn’t be verified will wait. Check their files in History before trying again.") }
        if deferred > 0 { messages.append("This review reached its file-check limit. Check the deferred items separately before downloading them.") }
        if unknownIdentity > 0 { messages.append("Items without a recognized platform ID can download, but can’t be checked for duplicates.") }
        return messages
    }
    var emptyActionMessage: String? {
        guard readyCount == 0 else { return nil }
        if unavailable > 0 {
            return "No items are ready. Reconnect the original storage, then check again."
        }
        if deferred > 0 { return "No items are ready. Select deferred items to check them separately." }
        if existing > 0 && uncertain == 0 && active == 0 && deferred == 0 {
            return "No items need downloading. To re-download a verified item, select that item on its own."
        }
        return "No items are ready. Review the archive statuses, then check again."
    }

    var summary: String {
        "New: \(new) · Existing: \(existing) · Missing: \(missing) · Storage unavailable: \(unavailable)\n" +
        "Needs verification: \(uncertain) · Active: \(active) · Repeated: \(repeated) · Unknown identity: \(unknownIdentity)" +
        (deferred > 0 ? " · Deferred checks: \(deferred)" : "")
    }

    static func evaluate(_ identities: [String?], active: Set<String>,
                         inspect: (String) throws -> TransferJournal.Admission?) throws -> Self {
        var result = Self()
        result.decisions.reserveCapacity(identities.count)
        result.labels.reserveCapacity(identities.count)
        var seen = Set<String>()
        seen.reserveCapacity(identities.count)
        for identity in identities {
            try Task.checkCancellation()
            guard let key = TransferJournal.reviewedMediaIdentity(identity) else {
                result.unknownIdentity += 1; result.append(.ready, "Ready — duplicate status unknown"); continue
            }
            guard seen.insert(key).inserted else {
                result.repeated += 1; result.append(.repeated, "Repeated in selection"); continue
            }
            if active.contains(key) { result.active += 1; result.append(.held, "Already active"); continue }
            guard let admission = try inspect(key) else {
                result.deferred += 1; result.append(.deferred, "File check deferred"); continue
            }
            switch admission {
            case .new: result.new += 1; result.append(.ready, "New")
            case .existing, .forced: result.existing += 1; result.append(.existing, "Verified existing — skip")
            case .missing: result.missing += 1; result.append(.ready, "Previously downloaded — file missing")
            case .storageUnavailable: result.unavailable += 1; result.append(.held, "Storage unavailable")
            case .needsVerification, .verificationBusy: result.uncertain += 1; result.append(.held, "Needs verification")
            case .active: result.active += 1; result.append(.held, "Already active")
            }
        }
        return result
    }

    private mutating func append(_ decision: Decision, _ label: String) {
        decisions.append(decision)
        labels.append(label)
    }
}
