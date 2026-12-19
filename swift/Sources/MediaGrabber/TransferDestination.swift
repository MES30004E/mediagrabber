import Darwin
import Foundation

/// A new child of an explicitly chosen existing directory. Reservation never
/// creates missing parents, reuses an existing child, or grants cleanup rights.
struct TransferDestination {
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

    private func validateIdentity() throws {
        guard volumeAt(directory) == volumeID else { throw Failure.storageUnavailable }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_dev == device, info.st_ino == inode else { throw Failure.replaced }
    }
}
