import CryptoKit
import Darwin
import Dispatch
import Foundation
import MediaGrabberPOSIX

/// A new child of an explicitly chosen existing directory. Reservation never
/// creates missing parents, reuses an existing child, or grants cleanup rights.
struct TransferDestination: Sendable {
    struct ConfirmedParent: Sendable {
        fileprivate let directory: URL
        fileprivate let volumeID: UUID
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
    }

    /// An explicit local preference, not a reserved destination or persistent
    /// sandbox grant. Device numbers may change when the same volume remounts.
    struct DefaultFolder: Codable, Sendable {
        private let path: String
        private let volumeID: UUID
        private let inode: ino_t

        var displayPath: String { path }

        static func select(_ folder: URL,
                           volumeAt: @Sendable (URL) -> UUID? = { TransferDestination.writableLocalVolume($0) }) throws -> Self {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            let parent = try TransferDestination.confirmParent(folder, volumeAt: volumeAt)
            guard FileManager.default.isWritableFile(atPath: parent.directory.path) else { throw Failure.invalidParent }
            return Self(path: parent.directory.path, volumeID: parent.volumeID, inode: parent.inode)
        }

        func savedData() throws -> Data { try JSONEncoder().encode(self) }

        static func restore(_ data: Data) -> Self? {
            guard !data.isEmpty, data.count <= 65_536, let folder = try? JSONDecoder().decode(Self.self, from: data),
                  folder.path.hasPrefix("/"), !folder.path.utf8.contains(0), folder.inode != 0 else { return nil }
            return folder
        }

        func recheck(volumeAt: @Sendable (URL) -> UUID? = { TransferDestination.writableLocalVolume($0) }) throws -> (URL, ConfirmedParent) {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            let current = try TransferDestination.confirmParent(folder, volumeAt: volumeAt)
            guard current.volumeID == volumeID else { throw Failure.storageUnavailable }
            guard current.directory.path == path, current.inode == inode else { throw Failure.replaced }
            guard FileManager.default.isWritableFile(atPath: path) else { throw Failure.invalidParent }
            return (folder, current)
        }
    }

    struct FileEvidence: Codable, Equatable, Sendable {
        let path: String
        let size: Int64
        let sha256: String
    }
    let directory: URL
    let volumeID: UUID
    private let device: dev_t
    private let inode: ino_t
    var workerDevice: UInt64 { UInt64(UInt32(bitPattern: device)) }
    var workerInode: UInt64 { UInt64(inode) }
    private let volumeAt: @Sendable (URL) -> UUID?

    enum Failure: Error { case invalidParent, storageUnavailable, reservationFailed, replaced, notEmpty, outsideReservation }
    enum ArchiveEvidence: Equatable, Sendable { case verified, missing, unavailable, unverified }

    static func writableLocalVolume(_ path: URL) -> UUID? {
        // Fresh URL instance avoids reusing resource metadata cached by the picker.
        let fresh = URL(fileURLWithPath: path.path)
        guard let info = try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsLocalKey, .volumeIsReadOnlyKey]),
              info.volumeIsLocal == true, info.volumeIsReadOnly == false,
              let identifier = info.volumeUUIDString else { return nil }
        return UUID(uuidString: identifier)
    }

    static func readableLocalVolume(_ path: URL) -> UUID? {
        let fresh = URL(fileURLWithPath: path.path)
        guard let info = try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsLocalKey]),
              info.volumeIsLocal == true, let identifier = info.volumeUUIDString else { return nil }
        return UUID(uuidString: identifier)
    }

    /// Verify only the explicitly selected file. Never follow a leaf symlink,
    /// copy the file or acquire authority to clean up its directory.
    static func verifyRelink(
        _ selected: URL, expected: FileEvidence,
        volumeAt: @escaping @Sendable (URL) -> UUID?
    ) -> (UUID, FileEvidence)? {
        guard selected.isFileURL, selected.host == nil || selected.host == "" || selected.host == "localhost",
              !selected.path.utf8.contains(0) else { return nil }
        let folder = selected.deletingLastPathComponent().resolvingSymlinksInPath()
        let candidate = folder.appendingPathComponent(selected.lastPathComponent)
        let evidence = FileEvidence(path: candidate.path, size: expected.size, sha256: expected.sha256)
        guard let volume = volumeAt(folder),
              recheckArchive(directory: folder.path, volumeID: volume, files: [candidate.path],
                             evidence: [evidence], volumeAt: volumeAt) == .verified else { return nil }
        return (volume, evidence)
    }

    /// Check a historical location without granting reservation or cleanup rights.
    static func recheckArchive(
        directory path: String, volumeID: UUID, files: [String], evidence: [FileEvidence]?,
        volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.readableLocalVolume($0) }
    ) -> ArchiveEvidence {
        guard path.hasPrefix("/"), !path.utf8.contains(0), !files.isEmpty, files.count <= 16,
              Set(files).count == files.count else { return .unverified }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        guard folder.standardizedFileURL.path == path, folder.resolvingSymlinksInPath().path == path,
              files.allSatisfy({ file in
                  let name = URL(fileURLWithPath: file).lastPathComponent
                  return !name.isEmpty && name != "." && name != ".." && !file.utf8.contains(0)
                      && file == folder.appendingPathComponent(name).path
              }) else { return .unverified }
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { return .unverified }
            let parent = folder.deletingLastPathComponent()
            guard volumeAt(parent) == volumeID else { return .unavailable }
            // Require the immediate parent to exist. A disappeared mount
            // cannot be mistaken for a deleted attempt on the system disk.
            var parentInfo = stat()
            guard lstat(parent.path, &parentInfo) == 0,
                  parentInfo.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return .unverified }
            var latest = stat()
            let stillMissing = lstat(path, &latest) != 0 && errno == ENOENT
            guard volumeAt(parent) == volumeID else { return .unavailable }
            return stillMissing ? .missing : .unverified
        }
        guard volumeAt(folder) == volumeID else { return .unavailable }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return .unverified }
        let location = Self(directory: folder, volumeID: volumeID, device: info.st_dev, inode: info.st_ino, volumeAt: volumeAt)
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return .unverified }
        defer { _ = close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
            return .unverified
        }
        var missing = 0
        for file in files {
            var entry = stat()
            if fstatat(fd, URL(fileURLWithPath: file).lastPathComponent, &entry, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { return .unverified }
                missing += 1
            } else if entry.st_mode & mode_t(S_IFMT) != mode_t(S_IFREG) || entry.st_dev != info.st_dev {
                return .unverified
            }
        }
        guard volumeAt(folder) == volumeID else { return .unavailable }
        guard (try? location.validateIdentity()) != nil else { return .unverified }
        if missing == files.count { return .missing }
        guard missing == 0, let evidence, evidence.map(\.path) == files else { return .unverified }
        let observed = location.captureEvidence(for: files)
        guard volumeAt(folder) == volumeID else { return .unavailable }
        return (try? location.validateIdentity()) != nil && observed == evidence ? .verified : .unverified
    }

    private static func openParent(
        _ parent: URL, volumeAt: @Sendable (URL) -> UUID?
    ) throws -> (ConfirmedParent, Int32) {
        guard parent.isFileURL, parent.host == nil || parent.host == "" || parent.host == "localhost",
              parent.path.hasPrefix("/"), !parent.path.utf8.contains(0) else {
            throw Failure.invalidParent
        }
        let root = parent.resolvingSymlinksInPath()
        let parentFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else { throw Failure.invalidParent }
        var opened = stat(), current = stat()
        do {
            guard let volume = volumeAt(root) else { throw Failure.storageUnavailable }
            guard fstat(parentFD, &opened) == 0, lstat(root.path, &current) == 0,
                  current.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  current.st_dev == opened.st_dev, current.st_ino == opened.st_ino else { throw Failure.replaced }
            return (.init(directory: root, volumeID: volume, device: opened.st_dev, inode: opened.st_ino), parentFD)
        } catch {
            _ = close(parentFD)
            throw error
        }
    }

    static func confirmParent(
        _ parent: URL, volumeAt: @Sendable (URL) -> UUID? = { TransferDestination.writableLocalVolume($0) }
    ) throws -> ConfirmedParent {
        let (snapshot, fd) = try openParent(parent, volumeAt: volumeAt)
        _ = close(fd)
        return snapshot
    }

    static func reserve(
        in parent: URL, attempt: UUID = UUID(),
        volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.writableLocalVolume($0) },
        confirmedParent: ConfirmedParent? = nil
    ) throws -> Self {
        let (opened, parentFD) = try openParent(parent, volumeAt: volumeAt)
        defer { _ = close(parentFD) }
        if let confirmedParent {
            guard opened.volumeID == confirmedParent.volumeID else { throw Failure.storageUnavailable }
            guard opened.directory.path == confirmedParent.directory.path, opened.device == confirmedParent.device,
                  opened.inode == confirmedParent.inode else { throw Failure.replaced }
        }
        let name = "MediaGrabber-\(attempt.uuidString)"
        let child = opened.directory.appendingPathComponent(name, isDirectory: true)
        guard mkdirat(parentFD, name, 0o700) == 0 else { throw Failure.reservationFailed }
        var info = stat()
        guard fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_dev == opened.device else {
            throw Failure.replaced
        }
        let result = Self(directory: child, volumeID: opened.volumeID, device: info.st_dev, inode: info.st_ino, volumeAt: volumeAt)
        try result.validateIdentity()
        return result
    }

    func validateEmpty() throws {
        try validateIdentity()
        guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw Failure.notEmpty
        }
    }

    /// The worker reports real paths, while macOS shortens `/private/tmp` to
    /// `/tmp`. Name the same folder one way. Validation still checks the
    /// folder's identity and every file.
    func reportedOutputs(_ paths: [String]) -> [String] {
        paths.map { path in
            let output = URL(fileURLWithPath: path)
            guard !path.utf8.contains(0), output.path == path,
                  output.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.path else { return path }
            return directory.appendingPathComponent(output.lastPathComponent).path
        }
    }

    func validateOutputs(_ paths: [String]) throws {
        try validateIdentity()
        guard !paths.isEmpty, Set(paths).count == paths.count else { throw Failure.outsideReservation }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.replaced }
        defer { _ = close(fd) }
        var folder = stat()
        guard fstat(fd, &folder) == 0, folder.st_dev == device, folder.st_ino == inode else {
            throw Failure.replaced
        }
        for path in paths {
            let output = URL(fileURLWithPath: path)
            let name = output.lastPathComponent
            var info = stat()
            guard !name.isEmpty, name != ".", name != "..", !path.utf8.contains(0),
                  path == directory.appendingPathComponent(name).path,
                  fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_dev == device, info.st_size > 0 else {
                throw Failure.outsideReservation
            }
        }
        try validateIdentity()
    }

    /// Best-effort evidence, not completion or duplicate-admission authority.
    /// Limit aggregate I/O so recording evidence cannot require re-reading
    /// an arbitrarily large transfer. A budget miss leaves no evidence.
    func captureEvidence(
        for paths: [String], byteBudget: Int64 = 64 * 1024 * 1024
    ) -> [FileEvidence]? {
        guard !paths.isEmpty, paths.count <= 16, Set(paths).count == paths.count,
              (try? validateIdentity()) != nil else { return nil }
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { return nil }
        defer { _ = close(directoryFD) }
        var info = stat()
        guard fstat(directoryFD, &info) == 0, info.st_dev == device, info.st_ino == inode else { return nil }
        let deadline = DispatchTime.now() + .seconds(2)
        var remaining = byteBudget
        var evidence: [FileEvidence] = []
        for path in paths {
            guard let item = fingerprint(path, relativeTo: directoryFD, remaining: remaining, deadline: deadline) else {
                return nil
            }
            remaining -= item.size
            evidence.append(item)
        }
        guard (try? validateIdentity()) != nil else { return nil }
        return evidence
    }

    private func fingerprint(
        _ path: String, relativeTo directoryFD: Int32, remaining: Int64, deadline: DispatchTime
    ) -> FileEvidence? {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        guard path == directory.appendingPathComponent(name).path,
              !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0),
              !Task.isCancelled, DispatchTime.now() < deadline else { return nil }
        var before = stat()
        guard fstatat(directoryFD, name, &before, AT_SYMLINK_NOFOLLOW) == 0,
              before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              before.st_dev == device, before.st_size > 0, before.st_size <= remaining else { return nil }
        let fd = mg_openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, Self.sameFile(before, opened) else { return nil }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 128 * 1024)
        var unread = before.st_size
        while unread > 0 {
            guard !Task.isCancelled, DispatchTime.now() < deadline else { return nil }
            let requested = Int(min(unread, Int64(buffer.count)))
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, requested) }
            guard count > 0 else { return nil }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(start: $0.baseAddress, count: count)) }
            unread -= Int64(count)
        }
        var lastFD = stat(), lastPath = stat()
        guard !Task.isCancelled, DispatchTime.now() < deadline,
              fstat(fd, &lastFD) == 0, fstatat(directoryFD, name, &lastPath, AT_SYMLINK_NOFOLLOW) == 0,
              Self.sameFile(before, lastFD), Self.sameFile(before, lastPath) else { return nil }
        return FileEvidence(path: path, size: before.st_size,
                            sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    static func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_mode == b.st_mode && a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    private func validateIdentity() throws {
        guard volumeAt(directory) == volumeID else { throw Failure.storageUnavailable }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_dev == device, info.st_ino == inode else { throw Failure.replaced }
    }
}
