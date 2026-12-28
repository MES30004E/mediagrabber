import Foundation
import MorganBackendClient

struct PreviewRow: Identifiable, Sendable {
    static let pageSize = 200
    let item: MediaItem
    let requiresMatchReview: Bool
    var id: UUID { item.sourceID }

    static func pageCount(for count: Int) -> Int {
        count / pageSize + (count % pageSize == 0 ? 0 : 1)
    }

    static func page(_ index: Int, of rows: [Self]) -> ArraySlice<Self> {
        guard index >= 0, index < pageCount(for: rows.count) else { return [] }
        let start = index * pageSize
        return rows[start..<min(start + pageSize, rows.count)]
    }
    var matchLabel: String {
        guard requiresMatchReview else { return "—" }
        guard let confidence = item.confidence, confidence.isFinite else { return "Unscored" }
        return (min(100, max(0, confidence)) / 100).formatted(.percent.precision(.fractionLength(0)))
    }
}

struct PreviewState {
    enum HistoryInputAction: Equatable { case unavailable, use, confirmReplacement }

    static func historyInputAction(input: String, hasInputGroups: Bool, isBusy: Bool) -> HistoryInputAction {
        if isBusy { return .unavailable }
        return input.isEmpty && !hasInputGroups ? .use : .confirmReplacement
    }

    static let maximumInputs = 100
    static let maximumPreviewRows = 5_000
    // Leave room for JSON escaping, the request envelope and configuration.
    static let maximumInputBytes = 128 * 1024
    static let maximumSingleInputBytes = 65_536
    // Workspace staging only. Each submitted group still uses the wire budget.
    static let maximumGroupedInputBytes = 512 * 1024
    enum InputIssue: Error, Equatable {
        case empty, tooMany(Int), tooLarge, invalidCharacters, unsupportedDrop

        var message: String {
            switch self {
            case .empty: return "Paste links or search terms to analyse."
            case .tooMany(let limit): return "Analyse up to \(limit) links or searches at a time. A playlist URL counts as one."
            case .tooLarge: return "The pasted input is too large. Split it into smaller requests."
            case .invalidCharacters: return "An entry contains hidden control characters. Paste plain links or search terms instead."
            case .unsupportedDrop: return "Drop one HTTP or HTTPS link without embedded sign-in details, or paste text into Download."
            }
        }
    }
    enum Stage: Equatable { case idle, analysing, ready, cancelled, failed }
    private(set) var stage = Stage.idle
    private(set) var requestID: UUID?
    private(set) var completedRequestID: UUID?
    private(set) var failure: BackendError?
    private(set) var reviewAccess: NativeAuthentication.ReviewAccess?
    private(set) var tableRows: [PreviewRow] = []
    private(set) var selected: Set<UUID> = []
    private(set) var requiresMatchReview = false
    private var pending: [PreviewRow] = []
    private var seen: Set<UUID> = []
    private var defaultSelection: Set<UUID> = []
    private var rowLimit = PreviewState.maximumPreviewRows

    /// Partial analysis rows are not selectable or transferable. This count
    /// is the only information published before the terminal event.
    var discoveredCount: Int { stage == .analysing ? pending.count : 0 }

    static func inputs(from text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Staging is local only. Preserve individual requests and permit the
    /// existing explicit grouping step, but never stage an invalid line.
    static func stagedInput(_ text: String, webLinkOnly: Bool = false) throws -> String {
        guard text.utf8.count <= maximumGroupedInputBytes else { throw InputIssue.tooLarge }
        guard !text.utf8.contains(where: { ($0 < 32 && $0 != 9 && $0 != 10 && $0 != 13) || $0 == 127 }) else {
            throw InputIssue.invalidCharacters
        }
        let lines = inputs(from: text)
        guard !lines.isEmpty else { throw InputIssue.empty }
        if webLinkOnly {
            guard lines.count == 1, let components = URLComponents(string: lines[0]),
                  let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = components.host, !host.isEmpty, components.user == nil, components.password == nil else {
                throw InputIssue.unsupportedDrop
            }
        }
        for line in lines {
            if let issue = inputIssue([line]) { throw issue }
        }
        return lines.joined(separator: "\n")
    }

    static func inputIssue(_ inputs: [String], limit: Int = maximumInputs) -> InputIssue? {
        guard !inputs.isEmpty else { return .empty }
        guard inputs.count <= limit else { return .tooMany(limit) }
        var total = 0
        for input in inputs {
            guard input.utf8.count <= maximumSingleInputBytes else { return .tooLarge }
            guard !input.utf8.contains(where: { ($0 < 32 && $0 != 9) || $0 == 127 }) else { return .invalidCharacters }
            total += input.utf8.count
            if total > maximumInputBytes { return .tooLarge }
        }
        return nil
    }

    /// Split explicit lines only. Never chop a URL or search in half, change
    /// its case, discard a duplicate, or accept a fragment of an overlong line.
    static func inputGroups(from text: String) -> [[String]]? {
        guard text.utf8.count <= maximumGroupedInputBytes else { return nil }
        let lines = inputs(from: text)
        guard !lines.isEmpty else { return nil }
        var groups: [[String]] = []
        var current: [String] = []
        var bytes = 0
        for line in lines {
            guard inputIssue([line]) == nil else { return nil }
            let cost = line.utf8.count + (current.isEmpty ? 0 : 1)
            if current.count == maximumInputs || bytes + cost > maximumInputBytes {
                groups.append(current)
                current = []
                bytes = 0
            }
            if !current.isEmpty { bytes += 1 }
            current.append(line)
            bytes += line.utf8.count
        }
        if !current.isEmpty { groups.append(current) }
        return groups.count > 1 ? groups : nil
    }

    /// Split a valid group in two after extraction hits its output budget or
    /// stops reporting results. One remote playlist is not divisible here.
    static func smallerGroups(_ lines: [String]) -> [[String]]? {
        guard lines.count > 1, inputIssue(lines) == nil else { return nil }
        let midpoint = (lines.count + 1) / 2
        return [Array(lines.prefix(midpoint)), Array(lines.dropFirst(midpoint))]
    }

    mutating func begin(_ id: UUID, maximumRows: Int = PreviewState.maximumPreviewRows) {
        self = Self()
        rowLimit = max(0, min(maximumRows, Self.maximumPreviewRows))
        requestID = id
        stage = .analysing
    }

    mutating func accept(_ message: BackendMessage) {
        guard stage == .analysing, message.requestID == requestID, message.eventType != nil else { return }
        switch message.payload {
        case .analysisItem(let value):
            if !seen.contains(value.item.sourceID) {
                guard pending.count < rowLimit else {
                    failure = .operationFailed("analysis.capacity")
                    finish(.failed)
                    return
                }
                seen.insert(value.item.sourceID)
                let match = Self.isMatchCandidate(value.item)
                pending.append(PreviewRow(item: value.item, requiresMatchReview: match))
                if !match { defaultSelection.insert(value.item.sourceID) }
            }
        case .analysisCompleted(let value):
            guard value.count == pending.count else { finish(.failed); return }
            reviewAccess = NativeAuthentication.ReviewAccess(workerValue: value.effectiveAuthentication)
            tableRows = pending
            requiresMatchReview = defaultSelection.count != tableRows.count
            selected = defaultSelection
            completedRequestID = requestID
            finish(.ready)
        case .analysisCancelled: finish(.cancelled)
        case .failure:
            if message.eventType == .analysisFailed || message.eventType == .error {
                failure = message.operationError
                finish(.failed)
            }
        default: break // Authentication notices can precede successful fallback.
        }
    }

    mutating func select(_ ids: Set<UUID>) {
        guard stage == .ready else { return }
        selected = seen.intersection(ids)
    }

    mutating func selectAll() {
        guard stage == .ready else { return }
        selected.formUnion(defaultSelection)
    }

    mutating func addDefaultSelection(on page: Set<UUID>) {
        guard stage == .ready else { return }
        selected.formUnion(defaultSelection.intersection(page))
    }

    func matchingRows(_ query: String) -> [PreviewRow] {
        (try? Self.matchingRows(tableRows, query: query, checkCancellation: {})) ?? []
    }

    struct SearchResult: Sendable {
        let rows: [PreviewRow]
        let ids: Set<UUID>
    }

    static func search(_ rows: [PreviewRow], query: String) async throws -> SearchResult {
        let task = Task.detached(priority: .userInitiated) {
            let matches = try Self.matchingRows(rows, query: query) { try Task.checkCancellation() }
            var ids = Set<UUID>()
            ids.reserveCapacity(matches.count)
            for row in matches {
                try Task.checkCancellation()
                ids.insert(row.id)
            }
            return SearchResult(rows: matches, ids: ids)
        }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: { task.cancel() }
    }

    private static func matchingRows(_ rows: [PreviewRow], query: String,
                                     checkCancellation: () throws -> Void) throws -> [PreviewRow] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return rows }
        return try rows.filter {
            try checkCancellation()
            return $0.item.title.localizedStandardContains(term) ||
            $0.item.uploader.localizedStandardContains(term) ||
            $0.item.source.localizedStandardContains(term) ||
            $0.item.collectionTitle.localizedStandardContains(term)
        }
    }

    /// Table bindings report selections only for visible rows. Keep selections
    /// made in a different search and never accept a hidden ID from the table.
    mutating func selectVisible(_ ids: Set<UUID>, visible: Set<UUID>) {
        guard stage == .ready else { return }
        selected.subtract(visible)
        selected.formUnion(ids.intersection(visible).intersection(seen))
    }

    func hiddenSelectionCount(visible: Set<UUID>) -> Int {
        selected.count - selected.intersection(visible).count
    }

    mutating func keepOnlyVisibleSelection(_ visible: Set<UUID>) {
        guard stage == .ready else { return }
        selected.formIntersection(visible)
    }

    func item(withID id: UUID) -> MediaItem? {
        tableRows.first(where: { $0.id == id })?.item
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
            seen = []; selected = []; tableRows = []; defaultSelection = []
            requiresMatchReview = false; completedRequestID = nil
            reviewAccess = nil
        }
    }
}
