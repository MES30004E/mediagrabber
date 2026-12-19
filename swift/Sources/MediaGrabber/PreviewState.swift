import Foundation
import MorganBackendClient

struct PreviewState {
    enum Stage: Equatable { case idle, analysing, ready, cancelled, failed }
    private(set) var stage = Stage.idle
    private(set) var requestID: UUID?
    private(set) var completedRequestID: UUID?
    private(set) var rows: [MediaItem] = []
    private(set) var selected: Set<UUID> = []
    private(set) var requiresMatchReview = false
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
            requiresMatchReview = rows.contains(where: Self.isMatchCandidate)
            selected = Set(rows.lazy.filter { !Self.isMatchCandidate($0) }.map(\.sourceID))
            completedRequestID = requestID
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
        guard stage == .ready else { return }
        selected.formUnion(rows.lazy.filter { !Self.isMatchCandidate($0) }.map(\.sourceID))
    }

    static func isMatchCandidate(_ item: MediaItem) -> Bool {
        if item.confidence != nil { return true }
        // Explicit metadata-source check also covers candidates with no score.
        guard let host = URLComponents(string: item.originalDisplayURL)?.host?.lowercased() else { return false }
        return host == "spotify.com" || host.hasSuffix(".spotify.com")
    }

    mutating func finish(_ result: Stage) {
        stage = result
        requestID = nil
        pending = []
        if result != .ready {
            seen = []; selected = []; rows = []; requiresMatchReview = false; completedRequestID = nil
        }
    }
}
