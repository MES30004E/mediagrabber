"""Nonblocking, process-owned identity leases shared with the native journal."""
import errno
import fcntl
import os
from pathlib import Path
import stat

from .media_identity import verified_media_key


class ArchiveIdentityLease:
    def __init__(self, descriptor: int):
        self._descriptor = descriptor

    def close(self) -> None:
        if self._descriptor >= 0:
            fd, self._descriptor = self._descriptor, -1
            os.close(fd)


def claim_archive_identity(database: Path, identity: str) -> ArchiveIdentityLease | None:
    """Return None only for contention. Never unlink a lock file on release."""
    if not verified_media_key(identity):
        raise ValueError("Invalid archive identity")
    folder = database.parent / ".archive-leases-v1"
    folder.mkdir(mode=0o700, exist_ok=True)
    directory_fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        name = identity.encode("ascii").hex()
        fd = os.open(name, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC | os.O_CREAT,
                     0o600, dir_fd=directory_fd)
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1:
                raise ValueError("Invalid archive lease file")
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as error:
                if error.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    return None
                raise
            lease = ArchiveIdentityLease(fd)
            fd = -1
            return lease
        finally:
            if fd >= 0:
                os.close(fd)
    finally:
        os.close(directory_fd)
