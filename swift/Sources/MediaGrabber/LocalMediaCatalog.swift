import Foundation
import UniformTypeIdentifiers

/// References explicitly imported in this window. It never scans the filesystem
/// and is not the durable download archive or History.
struct LocalMediaCatalog {
    enum Kind: String, CaseIterable { case all = "All media", video = "Video", audio = "Audio", other = "Other" }
    enum Order: String, CaseIterable { case recent = "Recently added", title = "Title" }

    struct Entry: Identifiable, Equatable {
        let url: URL
        let kind: Kind
        var id: URL { url }
        var title: String { url.lastPathComponent }
    }

    private(set) var entries: [Entry] = []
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
        guard let current = known[key], let index = entries.firstIndex(where: { $0.url == current }) else { return false }
        entries.remove(at: index)
        known.removeValue(forKey: key)
        sortTitles()
        return true
    }

    private mutating func sortTitles() {
        byTitle = entries.sorted {
            let comparison = $0.title.localizedStandardCompare($1.title)
            if comparison == .orderedSame { return $0.url.absoluteString < $1.url.absoluteString }
            return comparison == .orderedAscending
        }
    }

    func matching(_ query: String, kind: Kind, order: Order) -> [Entry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches: (Entry) -> Bool = {
            (kind == .all || $0.kind == kind) && (term.isEmpty || $0.title.localizedStandardContains(term))
        }
        switch order {
        case .recent: return entries.reversed().filter(matches)
        case .title: return byTitle.filter(matches)
        }
    }
}
