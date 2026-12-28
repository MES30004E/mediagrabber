import Combine
import Foundation

/// View state for one confirmed batch. This has no storage or dispatch authority.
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

    let id = UUID()
    private var items: [Item]
    private var states: [UUID: Status]
    private(set) var completedIDs: Set<UUID> = []
    private var finished = false

    init(items: [Item]) {
        self.items = items
        states = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.initial) })
    }

    var completedCount: Int { completedIDs.count }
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
        if update.status.isCompleted { completedIDs.insert(update.id) }
    }

    func finish() {
        guard !finished else { return }
        objectWillChange.send()
        finished = true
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
