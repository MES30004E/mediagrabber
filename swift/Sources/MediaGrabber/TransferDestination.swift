import CryptoKit
import Darwin
import Dispatch
import Foundation

/// A new child of an explicitly chosen existing directory. Reservation never
/// creates missing parents, reuses an existing child, or grants cleanup rights.
struct TransferDestination: Sendable {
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

    static func writableLocalVolume(_ path: URL) -> UUID? {
        // Fresh URL instance avoids reusing resource metadata cached by the picker.
        let fresh = URL(fileURLWithPath: path.path)
        guard let info = try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsLocalKey, .volumeIsReadOnlyKey]),
              info.volumeIsLocal == true, info.volumeIsReadOnly == false,
              let identifier = info.volumeUUIDString else { return nil }
        return UUID(uuidString: identifier)
    }

    static func reserve(
        in parent: URL, attempt: UUID = UUID(),
        volumeAt: @escaping @Sendable (URL) -> UUID? = { TransferDestination.writableLocalVolume($0) }
    ) throws -> Self {
        guard parent.isFileURL, parent.host == nil || parent.host == "" || parent.host == "localhost" else {
            throw Failure.invalidParent
        }
        let root = parent.resolvingSymlinksInPath()
        guard let volume = volumeAt(root) else { throw Failure.storageUnavailable }
        let parentFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else { throw Failure.invalidParent }
        defer { _ = close(parentFD) }
        let name = "MediaGrabber-\(attempt.uuidString)"
        let child = root.appendingPathComponent(name, isDirectory: true)
        guard mkdirat(parentFD, name, 0o700) == 0 else { throw Failure.reservationFailed }
        var info = stat()
        guard fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw Failure.replaced
        }
        let result = Self(directory: child, volumeID: volume, device: info.st_dev, inode: info.st_ino, volumeAt: volumeAt)
        try result.validateIdentity()
        return result
    }

    func validateEmpty() throws {
        try validateIdentity()
        guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw Failure.notEmpty
        }
    }

    func validateOutputs(_ paths: [String]) throws {
        try validateIdentity()
        guard !paths.isEmpty else { throw Failure.outsideReservation }
        for path in paths {
            let output = URL(fileURLWithPath: path)
            var info = stat()
            guard path.hasPrefix("/"), !output.pathComponents.contains(".."),
                  output.deletingLastPathComponent().resolvingSymlinksInPath().path == directory.path,
                  lstat(path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_dev == device, info.st_size > 0 else {
                throw Failure.outsideReservation
            }
        }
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
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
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

    private static func sameFile(_ a: stat, _ b: stat) -> Bool {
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
