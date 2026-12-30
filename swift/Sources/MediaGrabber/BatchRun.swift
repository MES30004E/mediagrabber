import Combine
import Foundation

/// Live state for one confirmed batch. User changes can veto waiting items,
/// but never admit an item or grant storage or cleanup authority.
@MainActor
final class BatchRun: ObservableObject {
    static let pageSize = 200
    let objectWillChange = ObservableObjectPublisher()

    enum Status: String, Equatable, Sendable {
        case waiting = "Waiting", checking = "Checking files", downloading = "Downloading"
        case completed = "Completed", completedWithWarnings = "Completed with warnings"
        case existing = "Skipped — existing copy", repeated = "Skipped — repeated"
        case held = "Held", deferred = "Held — file check pending", failed = "Failed"
        case interrupted = "Interrupted", notStarted = "Not started"
        case cancelled = "Cancelled before start"

        var isCompleted: Bool { self == .completed || self == .completedWithWarnings }

        var filter: Filter {
            switch self {
            case .waiting: return .waiting
            case .checking, .downloading: return .active
            case .completed, .completedWithWarnings: return .completed
            case .existing, .repeated, .held, .deferred: return .heldOrSkipped
            case .failed, .interrupted, .notStarted, .cancelled: return .unfinished
            }
        }

        init(decision: ArchiveBatchReview.Decision, forceVerified: Bool) {
            switch decision {
            case .ready: self = .waiting
            case .existing: self = forceVerified ? .waiting : .existing
            case .held: self = .held
            case .repeated: self = .repeated
            case .deferred: self = .deferred
            }
        }
    }

    enum Filter: String, CaseIterable {
        case all = "All items", waiting = "Waiting", active = "In progress", completed = "Completed"
        case unfinished = "Unfinished", heldOrSkipped = "Held or skipped"
    }

    struct Item {
        let id: UUID
        let title: String
        let initial: Status
        var mediaIdentity: String? = nil
        var choice: TransferPreferences? = nil
    }

    struct Update: Sendable {
        let id: UUID
        let status: Status
    }

    struct Row: Identifiable {
        let id: UUID
        let title: String
        let status: Status
    }

    enum Start: Equatable, Sendable { case start, cancelled }

    let id = UUID()
    private var items: [Int: Item]
    private var positions: [UUID: Int]
    // IndexSet keeps contiguous runs compact and never changes original
    // positions when a row's status changes or completed rows are cleared.
    private var indices: [Filter: IndexSet] = [:]
    private var states: [UUID: Status]
    private(set) var completedIDs: Set<UUID> = []
    private var finished = false
    private var waitingIDs: Set<UUID>
    private(set) var cancelledCount = 0

    init(items: [Item]) {
        self.items = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.offset, $0.element) })
        positions = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, $0.offset) })
        states = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.initial) })
        waitingIDs = Set(items.lazy.filter { $0.initial == .waiting }.map(\.id))
        indices[.all] = IndexSet(integersIn: 0..<items.count)
        for (position, item) in items.enumerated() { indices[item.initial.filter, default: IndexSet()].insert(position) }
    }

    var completedCount: Int { completedIDs.count }
    var allWaiting: Set<UUID> { finished ? [] : waitingIDs }
    var pageCount: Int { pageCount(in: .all) }

    func count(in filter: Filter) -> Int { indices[filter]?.count ?? 0 }

    func pageCount(in filter: Filter) -> Int { (count(in: filter) + Self.pageSize - 1) / Self.pageSize }

    func page(_ index: Int, in filter: Filter = .all) -> [Row] {
        guard index >= 0, index < pageCount(in: filter), let matches = indices[filter] else { return [] }
        var skip = index * Self.pageSize
        var rows: [Row] = []
        rows.reserveCapacity(Self.pageSize)
        for range in matches.rangeView {
            guard skip < range.count else { skip -= range.count; continue }
            let start = range.lowerBound + skip
            let end = min(range.upperBound, start + Self.pageSize - rows.count)
            for position in start..<end {
                if let item = items[position] {
                    rows.append(Row(id: item.id, title: item.title, status: shownStatus(item)))
                }
            }
            if rows.count == Self.pageSize { break }
            skip = 0
        }
        return rows
    }

    func visibleSelection(_ selection: Set<UUID>, on page: Int, in filter: Filter) -> Set<UUID> {
        selection.intersection(self.page(page, in: filter).map(\.id))
    }

    private func shownStatus(_ item: Item) -> Status {
        let state = states[item.id] ?? item.initial
        guard finished else { return state }
        switch state {
        case .downloading: return .interrupted
        case .waiting, .checking: return .notStarted
        default: return state
        }
    }

    private func setStatus(_ status: Status, for id: UUID, previously prior: Status) {
        states[id] = status
        if prior.filter != status.filter, let position = positions[id] {
            indices[prior.filter]?.remove(position)
            indices[status.filter, default: IndexSet()].insert(position)
        }
    }

    func apply(_ update: Update) {
        guard !finished, let prior = states[update.id],
              prior != update.status, prior == .waiting || prior == .checking || prior == .downloading else { return }
        objectWillChange.send()
        setStatus(update.status, for: update.id, previously: prior)
        if update.status != .waiting { waitingIDs.remove(update.id) }
        if update.status.isCompleted { completedIDs.insert(update.id) }
    }

    func finish() {
        guard !finished else { return }
        objectWillChange.send()
        finished = true
        for scope in [Filter.waiting, .active] {
            if let remaining = indices.removeValue(forKey: scope) {
                indices[.unfinished, default: IndexSet()].formUnion(remaining)
            }
        }
    }

    func waiting(in selection: Set<UUID>) -> Set<UUID> {
        allWaiting.intersection(selection)
    }

    @discardableResult
    func cancelWaiting(_ confirmed: Set<UUID>, notifying pause: BatchPause? = nil) -> Int {
        let cancelled = waiting(in: confirmed)
        guard !cancelled.isEmpty else { return 0 }
        objectWillChange.send()
        // Apply large cancellations in position order rather than repeatedly
        // fragmenting and rejoining the ordered index in hash iteration order.
        for position in cancelled.compactMap({ positions[$0] }).sorted() {
            if let id = items[position]?.id { setStatus(.cancelled, for: id, previously: .waiting) }
        }
        waitingIDs.subtract(cancelled)
        cancelledCount += cancelled.count
        // Reconsider the current row without changing the pause state. An
        // active worker still owns its current transfer, and when all rows
        // are cancelled the eligibility check bypasses the pause entirely.
        pause?.waitingItemsChanged()
        return cancelled.count
    }

    func beginChecking(_ id: UUID) -> Start {
        guard isWaiting(id) else { return .cancelled }
        apply(.init(id: id, status: .checking))
        return .start
    }

    func isWaiting(_ id: UUID) -> Bool { !finished && waitingIDs.contains(id) }

    func freshReview(for selection: Set<UUID>) -> FreshReviewInput? {
        guard finished, !selection.isEmpty else { return nil }
        var links: [String] = []
        var seen = Set<String>()
        var choices: [String: TransferPreferences] = [:]
        var missing = 0, duplicates = 0
        for position in selection.compactMap({ positions[$0] }).sorted() {
            if let item = items[position], shownStatus(item).filter == .unfinished {
                guard let link = TransferJournal.freshReviewURL(for: item.mediaIdentity)?.absoluteString else {
                    missing += 1
                    continue
                }
                if let identity = item.mediaIdentity, let choice = item.choice { choices[identity] = choice }
                if seen.insert(link).inserted { links.append(link) }
                else { duplicates += 1 }
            }
        }
        guard !links.isEmpty || missing > 0 else { return nil }
        return FreshReviewInput(links: links, missingLinkCount: missing, duplicateLinkCount: duplicates, choices: choices)
    }

    func clearCompleted(_ confirmed: Set<UUID>) {
        let cleared = completedIDs.intersection(confirmed)
        guard !cleared.isEmpty else { return }
        objectWillChange.send()
        for id in cleared {
            states.removeValue(forKey: id)
            if let position = positions.removeValue(forKey: id) {
                items.removeValue(forKey: position)
                indices[.all]?.remove(position)
                indices[.completed]?.remove(position)
            }
        }
        completedIDs.subtract(cleared)
    }
}
