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

    struct Item {
        let id: UUID
        let title: String
        let initial: Status
        var mediaIdentity: String? = nil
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

    struct FreshReview {
        let links: [String]
        let missingLinkCount: Int
        let duplicateLinkCount: Int
    }

    let id = UUID()
    private var items: [Item]
    private var states: [UUID: Status]
    private(set) var completedIDs: Set<UUID> = []
    private var finished = false
    private var waitingIDs: Set<UUID>
    private(set) var cancelledCount = 0

    init(items: [Item]) {
        self.items = items
        states = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.initial) })
        waitingIDs = Set(items.lazy.filter { $0.initial == .waiting }.map(\.id))
    }

    var completedCount: Int { completedIDs.count }
    var allWaiting: Set<UUID> { finished ? [] : waitingIDs }
    var pageCount: Int { (items.count + Self.pageSize - 1) / Self.pageSize }

    func page(_ index: Int) -> [Row] {
        guard index >= 0, index < pageCount else { return [] }
        let start = index * Self.pageSize
        return items[start..<min(start + Self.pageSize, items.count)].map { item in
            var state = states[item.id] ?? item.initial
            if finished {
                if state == .downloading { state = .interrupted }
                if state == .waiting || state == .checking { state = .notStarted }
            }
            return Row(id: item.id, title: item.title, status: state)
        }
    }

    func apply(_ update: Update) {
        guard !finished, let prior = states[update.id],
              prior != update.status, prior == .waiting || prior == .checking || prior == .downloading else { return }
        objectWillChange.send()
        states[update.id] = update.status
        if update.status != .waiting { waitingIDs.remove(update.id) }
        if update.status.isCompleted { completedIDs.insert(update.id) }
    }

    func finish() {
        guard !finished else { return }
        objectWillChange.send()
        finished = true
    }

    func waiting(in selection: Set<UUID>) -> Set<UUID> {
        allWaiting.intersection(selection)
    }

    @discardableResult
    func cancelWaiting(_ confirmed: Set<UUID>, resuming pause: BatchPause? = nil) -> Int {
        let cancelled = waiting(in: confirmed)
        guard !cancelled.isEmpty else { return 0 }
        objectWillChange.send()
        for id in cancelled { states[id] = .cancelled }
        waitingIDs.subtract(cancelled)
        cancelledCount += cancelled.count
        // Let the scheduler settle its receipt when there is nothing left
        // to start. An active worker still owns its current transfer.
        if waitingIDs.isEmpty { pause?.resume() }
        return cancelled.count
    }

    func beginChecking(_ id: UUID) -> Start {
        guard !finished, waitingIDs.contains(id) else { return .cancelled }
        apply(.init(id: id, status: .checking))
        return .start
    }

    func freshReview(for selection: Set<UUID>) -> FreshReview? {
        guard finished, !selection.isEmpty else { return nil }
        var links: [String] = []
        var seen = Set<String>()
        var missing = 0, duplicates = 0
        for item in items where selection.contains(item.id) {
            switch states[item.id] ?? item.initial {
            case .failed, .interrupted, .notStarted, .cancelled, .waiting, .checking, .downloading:
                guard let link = TransferJournal.freshReviewURL(for: item.mediaIdentity)?.absoluteString else {
                    missing += 1
                    continue
                }
                if seen.insert(link).inserted { links.append(link) }
                else { duplicates += 1 }
            default: break
            }
        }
        guard !links.isEmpty || missing > 0 else { return nil }
        return FreshReview(links: links, missingLinkCount: missing, duplicateLinkCount: duplicates)
    }

    func clearCompleted(_ confirmed: Set<UUID>) {
        let cleared = completedIDs.intersection(confirmed)
        guard !cleared.isEmpty else { return }
        objectWillChange.send()
        items.removeAll { cleared.contains($0.id) }
        for id in cleared { states.removeValue(forKey: id) }
        completedIDs.subtract(cleared)
    }
}
