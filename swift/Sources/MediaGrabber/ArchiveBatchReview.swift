import Foundation

/// Review suggestions only. Actual transfers must independently claim the
/// identity lease and revalidate evidence before reserving a destination.
struct ArchiveBatchReview: Equatable, Sendable {
    enum Decision: Equatable, Sendable {
        case ready, existing, held, repeated, deferred

        func permitsDownload(forceVerified: Bool) -> Bool {
            self == .ready || (forceVerified && self == .existing)
        }
    }
    private(set) var decisions: [Decision] = []
    private(set) var labels: [String] = []
    private var identityOrder: [String?] = []
    private var checked: [String: TransferJournal.Admission] = [:]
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
        actionSummary(forceVerified: false)
    }

    func actionSummary(forceVerified: Bool) -> String {
        let held = unavailable + uncertain + active + deferred
        let reDownloads = forceVerified ? existing : 0
        return "\(readyCount + reDownloads) ready · \(existing - reDownloads + repeated) skipped · \(held) held"
    }

    var guidance: [String] {
        var messages: [String] = []
        if missing > 0 { messages.append("Missing files are eligible to download again. To recover a moved file instead, locate it from History.") }
        if unavailable > 0 { messages.append("Items on unavailable storage will wait. Reconnect the original drive and check again.") }
        if uncertain > 0 { messages.append("Items that couldn’t be verified will wait. Check their files in History before trying again.") }
        if deferred > 0 { messages.append("Some file checks are still pending. Use Check More Items to continue without changing your selection.") }
        if unknownIdentity > 0 { messages.append("Items without a recognized platform ID can download, but can’t be checked for duplicates.") }
        return messages
    }
    var emptyActionMessage: String? {
        guard readyCount == 0 else { return nil }
        if unavailable > 0 {
            return deferred > 0
                ? "No items are ready yet. Use Check More Items, or reconnect the original storage and check again."
                : "No items are ready. Reconnect the original storage, then check again."
        }
        if deferred > 0 { return "No items are ready. Use Check More Items to continue reviewing this selection." }
        if existing > 0 && uncertain == 0 && active == 0 && deferred == 0 {
            return "No items need downloading. Use Force Re-download Verified Copies to explicitly download new copies."
        }
        return "No items are ready. Review the archive statuses, then check again."
    }

    var summary: String {
        "New: \(new) · Existing: \(existing) · Missing: \(missing) · Storage unavailable: \(unavailable)\n" +
        "Needs verification: \(uncertain) · Active: \(active) · Repeated: \(repeated) · Unknown identity: \(unknownIdentity)" +
        (deferred > 0 ? " · Deferred checks: \(deferred)" : "")
    }

    static func pendingIdentities(_ identities: [String?], continuing previous: Self?) -> Set<String> {
        let order = identities.map(TransferJournal.reviewedMediaIdentity)
        let checked = previous?.reusableChecks(for: order) ?? [:]
        return Set(order.compactMap { $0 }.filter { checked[$0] == nil })
    }

    static func evaluate(_ identities: [String?], active: Set<String>, continuing previous: Self? = nil,
                         inspect: (String) throws -> TransferJournal.Admission?) throws -> Self {
        var result = Self()
        result.identityOrder = identities.map(TransferJournal.reviewedMediaIdentity)
        let reusable = previous?.reusableChecks(for: result.identityOrder) ?? [:]
        result.decisions.reserveCapacity(identities.count)
        result.labels.reserveCapacity(identities.count)
        var seen = Set<String>()
        seen.reserveCapacity(identities.count)
        for identity in result.identityOrder {
            try Task.checkCancellation()
            guard let key = identity else {
                result.unknownIdentity += 1; result.append(.ready, "Ready — duplicate status unknown"); continue
            }
            guard seen.insert(key).inserted else {
                result.repeated += 1; result.append(.repeated, "Repeated in selection"); continue
            }
            if active.contains(key) { result.active += 1; result.append(.held, "Already active"); continue }
            let lookup = try reusable[key] ?? inspect(key)
            guard let admission = lookup else {
                result.deferred += 1; result.append(.deferred, "File check deferred"); continue
            }
            result.checked[key] = admission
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

    private func reusableChecks(for order: [String?]) -> [String: TransferJournal.Admission] {
        // These are session-local review suggestions, not transfer permission.
        order == identityOrder ? checked : [:]
    }

    private mutating func append(_ decision: Decision, _ label: String) {
        decisions.append(decision)
        labels.append(label)
    }
}
