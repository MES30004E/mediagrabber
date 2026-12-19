import Foundation
import MorganBackendClient

struct PreviewState {
    enum Stage: Equatable { case idle, analysing, ready, cancelled, failed }
    private(set) var stage = Stage.idle
    private(set) var requestID: UUID?
    private(set) var rows: [MediaItem] = []
    private(set) var selected: Set<UUID> = []
    private var pending: [MediaItem] = []
    private var seen: Set<UUID> = []

    static func inputs(from text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    mutating func begin(_ id: UUID) {
        self = Self()
        requestID = id
        stage = .analysing
    }

    mutating func accept(_ message: BackendMessage) {
        guard stage == .analysing, message.requestID == requestID, message.eventType != nil else { return }
        switch message.payload {
        case .analysisItem(let value):
            if seen.insert(value.item.sourceID).inserted { pending.append(value.item) }
        case .analysisCompleted(let value):
            guard value.count == pending.count else { finish(.failed); return }
            rows = pending
            selected = seen
            finish(.ready)
        case .analysisCancelled: finish(.cancelled)
        case .failure:
            if message.eventType == .analysisFailed || message.eventType == .error { finish(.failed) }
        default: break // Authentication notices can precede successful fallback.
        }
    }

    mutating func select(_ ids: Set<UUID>) {
        guard stage == .ready else { return }
        selected = seen.intersection(ids)
    }

    mutating func selectAll() {
        if stage == .ready { selected = seen }
    }

    mutating func finish(_ result: Stage) {
        stage = result
        requestID = nil
        pending = []
        if result != .ready { seen = []; selected = []; rows = [] }
    }
}
