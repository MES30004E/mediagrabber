import Darwin
import Foundation
import MediaGrabberPOSIX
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
        let fd = mg_openat(AT_FDCWD, lock.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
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
    @Published private(set) var saving = false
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

    @MainActor
    func importSelected(_ urls: [URL]) async -> ImportResult? {
        if urls.isEmpty { return ImportResult(accepted: [], added: 0, alreadyListed: 0, unsupported: 0) }
        return await update(failureMessage: "The Library couldn’t save these files. The previous list is unchanged.") { next in
            let count = next.entries.count
            let accepted = next.add(urls)
            let added = next.entries.count - count
            return (ImportResult(accepted: accepted, added: added, alreadyListed: accepted.count - added,
                                 unsupported: urls.count - accepted.count), added != 0)
        }
    }

    @MainActor
    func replaceReference(_ old: URL, with new: URL) async -> Bool {
        let result: Bool? = await update(
            failureMessage: "The new file location couldn’t be saved. The Library entry is unchanged.",
            unchangedMessage: "The Library entry changed, or the selected file is already listed."
        ) { next in
            let replaced = next.replaceReference(old, with: new)
            return (replaced, replaced)
        }
        return result ?? false
    }

    /// Remove only the catalog reference; never touch the referenced file.
    @discardableResult
    @MainActor
    func removeReference(_ url: URL) async -> Bool {
        let result: Bool? = await update(
            failureMessage: "The Library entry couldn’t be removed. The previous list is unchanged.",
            unchangedMessage: "The Library entry is no longer listed."
        ) { next in
            let removed = next.removeReference(url)
            return (removed, removed)
        }
        return result ?? false
    }

    @MainActor
    func removeReferences(_ references: Set<URL>) async -> Set<URL>? {
        guard !references.isEmpty else { return [] }
        return await update(failureMessage: "The Library entries couldn’t be removed. The previous list is unchanged.") { next in
            let removed = next.removeReferences(references)
            return (removed, !removed.isEmpty)
        }
    }

    /// One accepted write at a time in this store. The sidecar lock protects
    /// the latest saved snapshot across processes.
    @MainActor
    func update<Result: Sendable>(
        failureMessage: String, unchangedMessage: String? = nil,
        _ apply: @escaping @Sendable (inout LocalMediaCatalog) -> (Result, Bool)
    ) async -> Result? {
        guard writable, !Task.isCancelled, !saving else { return nil }
        saving = true
        defer { saving = false }
        let file = self.file
        let snapshot = catalog
        do {
            let (latest, result, changed) = try await Task.detached(priority: .userInitiated) { () -> (LocalMediaCatalog, Result, Bool) in
                if let file {
                    let (latest, (result, changed)) = try file.update { next in
                        let result = apply(&next)
                        return (result, result.1)
                    }
                    return (latest, result, changed)
                }
                var next = snapshot
                let (result, changed) = apply(&next)
                return (changed ? next : snapshot, result, changed)
            }.value
            // A committed snapshot must reach other windows even if the
            // initiating view was canceled while it was being written.
            catalog = latest
            message = changed ? nil : unchangedMessage
            return result
        } catch LibraryFile.InvalidCatalog.busy {
            message = "The Library is being saved by another MediaGrabber instance. Try again."
            return nil
        } catch {
            message = failureMessage
            return nil
        }
    }
}
