import Darwin
import Foundation
import SwiftUI

struct LibraryFile: Sendable {
    let url: URL
    static let maximumEntries = 10_000
    private static let maximumBytes = 8 * 1024 * 1024
    enum InvalidCatalog: Error { case unsupported, oversized, invalidReferences, unsafeFile, busy }

    private struct Document: Codable {
        let version: Int
        let urls: [URL]
    }

    func load() throws -> LocalMediaCatalog {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            guard errno == ENOENT else { throw InvalidCatalog.unsafeFile }
            return LocalMediaCatalog()
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw InvalidCatalog.unsafeFile
        }
        let bytes = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
        guard bytes.count <= Self.maximumBytes else { throw InvalidCatalog.oversized }
        let document = try JSONDecoder().decode(Document.self, from: bytes)
        guard document.version == 1 else { throw InvalidCatalog.unsupported }
        guard document.urls.count <= Self.maximumEntries else { throw InvalidCatalog.oversized }
        var catalog = LocalMediaCatalog()
        catalog.add(document.urls)
        guard catalog.entries.count == document.urls.count else {
            throw InvalidCatalog.invalidReferences
        }
        return catalog
    }

    private func save(_ catalog: LocalMediaCatalog) throws {
        guard catalog.entries.count <= Self.maximumEntries else { throw InvalidCatalog.oversized }
        let bytes = try JSONEncoder().encode(Document(version: 1, urls: catalog.entries.map(\.url)))
        guard bytes.count <= Self.maximumBytes else { throw InvalidCatalog.oversized }
        try bytes.write(to: url, options: .atomic)
    }

    /// All cooperating writers reload while holding a stable sidecar lock.
    /// Locking the JSON inode itself would break across atomic replacements.
    func update<Result>(_ apply: (inout LocalMediaCatalog) -> (Result, Bool)) throws -> (LocalMediaCatalog, Result) {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let lock = parent.appendingPathComponent(".\(url.lastPathComponent).lock")
        let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw InvalidCatalog.unsafeFile }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            throw InvalidCatalog.unsafeFile
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw InvalidCatalog.busy }
        var latest = try load()
        let (result, changed) = apply(&latest)
        if changed { try save(latest) }
        return (latest, result)
    }
}

/// One observable catalog is shared by the process's windows. A failed read never
/// silently replaces the existing file; failed writes leave the prior list intact.
final class LibraryStore: ObservableObject {
    @Published private(set) var catalog = LocalMediaCatalog()
    @Published private(set) var message: String?
    @Published private(set) var importing = false
    private var writable = true
    private let file: LibraryFile?

    struct ImportResult: Equatable, Sendable {
        let accepted: [URL]
        let added: Int
        let alreadyListed: Int
        let unsupported: Int
    }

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
        addReporting(urls)?.accepted ?? []
    }

    func addReporting(_ urls: [URL]) -> ImportResult? {
        guard writable, !importing else { return nil }
        if urls.isEmpty { return ImportResult(accepted: [], added: 0, alreadyListed: 0, unsupported: 0) }
        do {
            let result = try update { next in Self.insert(urls, into: &next) }
            message = nil
            return result
        } catch LibraryFile.InvalidCatalog.busy {
            message = "The Library is being saved by another MediaGrabber instance. Try again."
            return nil
        } catch {
            message = "The Library couldn’t save these files. The previous list is unchanged."
            return nil
        }
    }

    /// Serialize manual imports with same-process edits. The sidecar lock
    /// still serializes the reload/replace transaction with other processes.
    @MainActor
    func importSelected(_ urls: [URL]) async -> ImportResult? {
        guard writable, !importing, !Task.isCancelled, !urls.isEmpty else { return nil }
        importing = true
        defer { importing = false }
        let file = self.file
        let snapshot = catalog
        do {
            let (latest, result) = try await Task.detached(priority: .userInitiated) {
                if let file { return try file.update { next in Self.insert(urls, into: &next) } }
                var next = snapshot
                let (result, _) = Self.insert(urls, into: &next)
                return (next, result)
            }.value
            // An accepted filesystem transaction is published even if its
            // view left the screen while the worker was saving the reference.
            catalog = latest
            message = nil
            return result
        } catch LibraryFile.InvalidCatalog.busy {
            message = "The Library is being saved by another MediaGrabber instance. Try again."
            return nil
        } catch {
            message = "The Library couldn’t save these files. The previous list is unchanged."
            return nil
        }
    }

    private static func insert(_ urls: [URL], into catalog: inout LocalMediaCatalog) -> (ImportResult, Bool) {
        let count = catalog.entries.count
        let accepted = catalog.add(urls)
        let added = catalog.entries.count - count
        return (ImportResult(accepted: accepted, added: added, alreadyListed: accepted.count - added,
                             unsupported: urls.count - accepted.count), added != 0)
    }

    func replaceReference(_ old: URL, with new: URL) -> Bool {
        guard writable, !importing else { return false }
        do {
            let replaced = try update { next in
                let replaced = next.replaceReference(old, with: new)
                return (replaced, replaced)
            }
            guard replaced else {
                message = "The Library entry changed, or the selected file is already listed."
                return false
            }
            message = nil
            return true
        } catch LibraryFile.InvalidCatalog.busy {
            message = "The Library is being saved by another MediaGrabber instance. Try again."
            return false
        } catch {
            message = "The new file location couldn’t be saved. The Library entry is unchanged."
            return false
        }
    }

    /// Remove only the catalog reference; never touch the referenced file.
    @discardableResult
    func removeReference(_ url: URL) -> Bool {
        guard writable, !importing else { return false }
        do {
            let removed = try update { next in
                let removed = next.removeReference(url)
                return (removed, removed)
            }
            message = removed ? nil : "The Library entry is no longer listed."
            return removed
        } catch LibraryFile.InvalidCatalog.busy {
            message = "The Library is being saved by another MediaGrabber instance. Try again."
            return false
        } catch {
            message = "The Library entry couldn’t be removed. The previous list is unchanged."
            return false
        }
    }

    private func update<Result>(_ apply: (inout LocalMediaCatalog) -> (Result, Bool)) throws -> Result {
        if let file {
            let (latest, result) = try file.update(apply)
            catalog = latest
            return result
        }
        var next = catalog
        let (result, changed) = apply(&next)
        if changed { catalog = next }
        return result
    }
}
