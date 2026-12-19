import Foundation
import SwiftUI

struct LibraryFile {
    let url: URL
    static let maximumEntries = 10_000
    private static let maximumBytes = 8 * 1024 * 1024
    enum InvalidCatalog: Error { case unsupported, oversized, invalidReferences }

    private struct Document: Codable {
        let version: Int
        let urls: [URL]
    }

    func load() throws -> LocalMediaCatalog {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return LocalMediaCatalog()
        }
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
        guard bytes.count <= Self.maximumBytes else { throw InvalidCatalog.oversized }
        let document = try JSONDecoder().decode(Document.self, from: bytes)
        guard document.version == 1 else { throw InvalidCatalog.unsupported }
        guard document.urls.count <= Self.maximumEntries else { throw InvalidCatalog.oversized }
        var catalog = LocalMediaCatalog()
        guard catalog.add(document.urls).count == document.urls.count else {
            throw InvalidCatalog.invalidReferences
        }
        return catalog
    }

    func save(_ catalog: LocalMediaCatalog) throws {
        guard catalog.entries.count <= Self.maximumEntries else { throw InvalidCatalog.oversized }
        let bytes = try JSONEncoder().encode(Document(version: 1, urls: catalog.entries.map(\.url)))
        guard bytes.count <= Self.maximumBytes else { throw InvalidCatalog.oversized }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url, options: .atomic)
    }
}

/// One process-owned catalog is shared by all its windows. A failed read never
/// silently replaces the existing file; failed writes leave the prior list intact.
final class LibraryStore: ObservableObject {
    @Published private(set) var catalog = LocalMediaCatalog()
    @Published private(set) var message: String?
    private var writable = true
    private let file: LibraryFile?

    init(file: LibraryFile?, previewFixture: URL? = nil) {
        self.file = file
        guard let file else {
            if let previewFixture { _ = catalog.add([previewFixture]) }
            return
        }
        do { catalog = try file.load() }
        catch {
            writable = false
            message = "The saved Library couldn’t be read. It hasn’t been changed."
        }
    }

    func add(_ urls: [URL]) -> [URL] {
        guard writable else { return [] }
        var next = catalog
        let accepted = next.add(urls)
        guard next.entries.count != catalog.entries.count else { return accepted }
        do {
            try file?.save(next)
            catalog = next
            message = nil
            return accepted
        } catch {
            message = "The Library couldn’t save these files. The previous list is unchanged."
            return []
        }
    }

    func replaceReference(_ old: URL, with new: URL) -> Bool {
        guard writable else { return false }
        var next = catalog
        guard next.replaceReference(old, with: new) else {
            message = "The Library entry changed, or the selected file is already listed."
            return false
        }
        do {
            try file?.save(next)
            catalog = next
            message = nil
            return true
        } catch {
            message = "The new file location couldn’t be saved. The Library entry is unchanged."
            return false
        }
    }
}
