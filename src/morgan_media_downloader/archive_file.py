"""Read-only archive probes. Invoke in an owned, time-bounded helper, not the UI."""
from dataclasses import dataclass
import hashlib
import os
from pathlib import Path
import re
import stat
from typing import Callable

from .archive_policy import FileEvidence


@dataclass(frozen=True, slots=True)
class Fingerprint:
    device: int
    inode: int
    size: int
    modified_ns: int
    changed_ns: int
    sha256: str


def _stamp(info: os.stat_result) -> tuple[int, int, int, int, int]:
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def check_file(
    path: Path,
    expected_volume: str,
    volume_at: Callable[[Path], str | None],
    previous: Fingerprint | None = None,
) -> tuple[FileEvidence, Fingerprint | None]:
    """Probe one absolute path. The adapter must identify its enclosing volume,
    including for a nonexistent leaf, and return None if it cannot prove it.
    """
    if not path.is_absolute() or ".." in path.parts or not expected_volume:
        return FileEvidence.UNVERIFIED, None

    def same_volume() -> bool:
        try:
            return volume_at(path) == expected_volume
        except OSError:
            return False

    if not same_volume():
        return FileEvidence.UNAVAILABLE, None
    located = False
    try:
        before = path.lstat()
        located = True
        if not stat.S_ISREG(before.st_mode) or before.st_size == 0:
            return FileEvidence.UNVERIFIED, None
        # Refuse final symlinks and avoid blocking if a regular file is raced
        # into a FIFO before open. No file content is modified.
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            opened = os.fstat(descriptor)
            if not stat.S_ISREG(opened.st_mode) or _stamp(opened) != _stamp(before):
                return FileEvidence.UNVERIFIED, None
            stamp = _stamp(opened)
            if previous is not None and stamp == (
                previous.device, previous.inode, previous.size,
                previous.modified_ns, previous.changed_ns,
            ):
                digest = previous.sha256
            else:
                hasher = hashlib.sha256()
                while chunk := os.read(descriptor, 1024 * 1024):
                    hasher.update(chunk)
                digest = hasher.hexdigest()
            if _stamp(os.fstat(descriptor)) != stamp or _stamp(path.lstat()) != stamp:
                return FileEvidence.UNVERIFIED, None
        finally:
            os.close(descriptor)
    except FileNotFoundError:
        # Only the initial path lookup is sufficient evidence of absence.
        if not same_volume():
            return FileEvidence.UNAVAILABLE, None
        return (FileEvidence.UNVERIFIED if located else FileEvidence.MISSING), None
    except OSError:
        return (FileEvidence.UNVERIFIED if same_volume() else FileEvidence.UNAVAILABLE), None
    if not same_volume():
        return FileEvidence.UNAVAILABLE, None
    if previous is not None and previous.sha256 != digest:
        return FileEvidence.CHANGED, None
    return FileEvidence.VERIFIED, Fingerprint(*stamp, digest)


def verify_relink(
    selected: Path,
    selected_volume: str,
    volume_at: Callable[[Path], str | None],
    historical_sha256: str,
) -> tuple[FileEvidence, Fingerprint | None]:
    """Compare only the selected file, with no writes or cleanup authority."""
    if re.fullmatch(r"[0-9a-f]{64}", historical_sha256) is None:
        return FileEvidence.UNVERIFIED, None
    status, fingerprint = check_file(selected, selected_volume, volume_at)
    if fingerprint is not None and fingerprint.sha256 != historical_sha256:
        return FileEvidence.CHANGED, None
    return status, fingerprint
