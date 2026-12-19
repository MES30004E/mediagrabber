import Darwin
import Foundation

/// A new child of an explicitly chosen existing directory. Reservation never
/// creates missing parents, reuses an existing child, or grants cleanup rights.
struct TransferDestination {
    let directory: URL
    private let device: dev_t
    private let inode: ino_t

    enum Failure: Error { case invalidParent, reservationFailed, replaced, notEmpty, outsideReservation }

    static func reserve(in parent: URL, attempt: UUID = UUID()) throws -> Self {
        guard parent.isFileURL, parent.host == nil || parent.host == "" || parent.host == "localhost" else {
            throw Failure.invalidParent
        }
        let root = parent.resolvingSymlinksInPath()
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
        let result = Self(directory: child, device: info.st_dev, inode: info.st_ino)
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
                  lstat(path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size > 0 else {
                throw Failure.outsideReservation
            }
        }
    }

    private func validateIdentity() throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_dev == device, info.st_ino == inode else { throw Failure.replaced }
    }
}
