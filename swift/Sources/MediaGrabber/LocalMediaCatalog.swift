import Foundation
import UniformTypeIdentifiers

/// References explicitly imported in this window. It never scans the filesystem
/// and is not the durable download archive or History.
struct LocalMediaCatalog: Sendable {
    enum Kind: String, CaseIterable, Sendable { case all = "All media", video = "Video", audio = "Audio", other = "Other" }
    enum Order: String, CaseIterable, Sendable { case recent = "Recently added", title = "Title" }

    struct Entry: Identifiable, Equatable, Sendable {
        let url: URL
        let kind: Kind
        var id: URL { url }
        var title: String { url.lastPathComponent }
    }

    private(set) var entries: [Entry] = []
    private(set) var revision = UUID()
    private var known: [URL: URL] = [:]
    private var byTitle: [Entry] = []

    // Some containers FFmpeg can open are not declared as movies or audio
    // on a clean macOS installation. Admission is not a playback promise.
    private static let extraVideoExtensions = ["mkv", "webm", "avi", "ts", "mts", "m2ts", "ogv", "flv"]
    private static let extraAudioExtensions = ["flac", "opus", "ogg", "oga", "wma"]

    static var videoPickerTypes: [UTType] {
        [.movie] + extraVideoExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    static var mediaPickerTypes: [UTType] {
        videoPickerTypes + [.audio] + extraAudioExtensions.compactMap { UTType(filenameExtension: $0) }
    }

    static func kind(of url: URL) -> Kind {
        let ext = url.pathExtension.lowercased()
        if extraVideoExtensions.contains(ext) { return .video }
        if extraAudioExtensions.contains(ext) { return .audio }
        let type = UTType(filenameExtension: ext)
        return type?.conforms(to: .audio) == true ? .audio :
            type?.conforms(to: .movie) == true ? .video : .other
    }

    private static func entry(for url: URL) -> Entry? {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
        return Entry(url: url, kind: kind(of: url))
    }

    @discardableResult
    mutating func add(_ urls: [URL]) -> [URL] {
        let previousCount = entries.count
        var accepted: [URL] = []
        for url in urls {
            guard let entry = Self.entry(for: url) else { continue }
            let key = url.standardizedFileURL
            if known[key] == nil {
                known[key] = url
                entries.append(entry)
            }
            if let existing = known[key] { accepted.append(existing) }
        }
        if entries.count != previousCount { sortTitles() }
        return accepted
    }

    /// Keep the entry's place; an existing second entry is never merged away.
    mutating func replaceReference(_ old: URL, with new: URL) -> Bool {
        let oldKey = old.standardizedFileURL
        let newKey = new.standardizedFileURL
        guard oldKey != newKey, known[newKey] == nil, let entry = Self.entry(for: new),
              let previous = known[oldKey], let index = entries.firstIndex(where: { $0.url == previous }) else {
            return false
        }
        entries[index] = entry
        known.removeValue(forKey: oldKey)
        known[newKey] = new
        sortTitles()
        return true
    }

    mutating func removeReference(_ url: URL) -> Bool {
        let key = url.standardizedFileURL
        guard let current = known[key] else { return false }
        return !removeReferences([current]).isEmpty
    }

    /// Remove only the exact references captured at confirmation. A relink
    /// from a different writer must not inherit the old removal request.
    mutating func removeReferences(_ selected: Set<URL>) -> Set<URL> {
        let removed = Set(selected.filter { known[$0.standardizedFileURL] == $0 })
        guard !removed.isEmpty else { return [] }
        entries.removeAll { removed.contains($0.id) }
        for url in removed { known.removeValue(forKey: url.standardizedFileURL) }
        sortTitles()
        return removed
    }

    private mutating func sortTitles() {
        revision = UUID()
        byTitle = entries.sorted {
            let comparison = $0.title.localizedStandardCompare($1.title)
            if comparison == .orderedSame { return $0.url.absoluteString < $1.url.absoluteString }
            return comparison == .orderedAscending
        }
    }

    func matching(_ query: String, kind: Kind, order: Order) -> [Entry] {
        (try? matching(query, kind: kind, order: order, checkCancellation: {})) ?? []
    }

    struct SearchResult: Sendable {
        static let pageSize = 200
        let entries: [Entry]
        let byID: [URL: Entry]
        let positions: [URL: Int]

        var pageCount: Int { (entries.count + Self.pageSize - 1) / Self.pageSize }

        func page(containing id: URL) -> Int? { positions[id].map { $0 / Self.pageSize } }

        func page(_ index: Int) -> ArraySlice<Entry> {
            guard index >= 0, index < pageCount else { return [] }
            let start = index * Self.pageSize
            return entries[start..<min(start + Self.pageSize, entries.count)]
        }

        func visibleSelection(_ selected: Set<URL>, on index: Int) -> Set<URL> {
            selected.intersection(page(index).map(\.id))
        }
    }

    func search(_ query: String, kind: Kind, order: Order) async throws -> SearchResult {
        let task = Task.detached(priority: .userInitiated) {
            let entries = try matching(query, kind: kind, order: order) { try Task.checkCancellation() }
            var byID: [URL: Entry] = [:]
            var positions: [URL: Int] = [:]
            byID.reserveCapacity(entries.count)
            positions.reserveCapacity(entries.count)
            for (index, entry) in entries.enumerated() {
                try Task.checkCancellation()
                byID[entry.id] = entry
                positions[entry.id] = index
            }
            return SearchResult(entries: entries, byID: byID, positions: positions)
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: { task.cancel() }
    }

    private func matching(_ query: String, kind: Kind, order: Order, checkCancellation: () throws -> Void) throws -> [Entry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches: (Entry) -> Bool = {
            (kind == .all || $0.kind == kind) && (term.isEmpty || $0.title.localizedStandardContains(term))
        }
        func collect<S: Sequence>(_ source: S) throws -> [Entry] where S.Element == Entry {
            var result: [Entry] = []
            for entry in source {
                try checkCancellation()
                if matches(entry) { result.append(entry) }
            }
            return result
        }
        switch order {
        case .recent: return try collect(entries.reversed())
        case .title: return try collect(byTitle)
        }
    }
}
