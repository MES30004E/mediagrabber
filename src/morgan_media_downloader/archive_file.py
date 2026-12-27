"""Read-only archive probes. Invoke in an owned, time-bounded helper, not the UI."""
from dataclasses import dataclass
import hashlib
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import time
from typing import Callable
from uuid import UUID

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
    *,
    should_stop: Callable[[], bool] = lambda: False,
    maximum_bytes: int | None = None,
) -> tuple[FileEvidence, Fingerprint | None]:
    """Probe one absolute path. The adapter must identify its enclosing volume,
    including for a nonexistent leaf, and return None if it cannot prove it.
    """
    if not path.is_absolute() or ".." in path.parts or not expected_volume or should_stop():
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
        if (not stat.S_ISREG(before.st_mode) or before.st_size == 0
                or (maximum_bytes is not None and before.st_size > maximum_bytes)):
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
                remaining = opened.st_size
                while remaining:
                    if should_stop():
                        return FileEvidence.UNVERIFIED, None
                    chunk = os.read(descriptor, min(remaining, 1024 * 1024))
                    if not chunk:
                        return FileEvidence.UNVERIFIED, None
                    hasher.update(chunk)
                    remaining -= len(chunk)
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
    if should_stop():
        return FileEvidence.UNVERIFIED, None
    if not same_volume():
        return FileEvidence.UNAVAILABLE, None
    if previous is not None and previous.sha256 != digest:
        return FileEvidence.CHANGED, None
    return FileEvidence.VERIFIED, Fingerprint(*stamp, digest)


def macos_volume_at(path: Path) -> UUID | None:
    """Identify the volume enclosing a file or a missing leaf, never guess."""
    if sys.platform != "darwin" or not path.is_absolute() or ".." in path.parts:
        return None
    try:
        parent = path.parent.resolve(strict=True)
        device = parent.stat().st_dev
        mount = parent
        while mount != mount.parent and mount.parent.stat().st_dev == device:
            mount = mount.parent
        info = plistlib.loads(subprocess.run(
            ["/usr/sbin/diskutil", "info", "-plist", str(mount)],
            capture_output=True, check=True, timeout=1,
        ).stdout)
        if not isinstance(info, dict) or not isinstance(info.get("MountPoint"), str):
            return None
        reported = Path(info["MountPoint"])
        if not reported.is_absolute() or reported.stat().st_dev != device:
            return None
        return UUID(info["VolumeUUID"])
    except (OSError, ValueError, TypeError, KeyError, plistlib.InvalidFileException, subprocess.SubprocessError):
        return None


def capture_completion_baseline(
    path: Path, cancelled: Callable[[], bool],
    *, volume_at: Callable[[Path], UUID | None] = macos_volume_at,
    maximum_bytes: int = 64 * 1024 * 1024,
) -> tuple[UUID, Fingerprint] | None:
    """Best-effort bounded reads from the worker, not from GUI callbacks."""
    deadline = time.monotonic() + 4

    def should_stop() -> bool:
        return cancelled() or time.monotonic() >= deadline

    if should_stop():
        return None
    try:
        volume = volume_at(path)
    except (OSError, ValueError):
        return None
    if volume is None:
        return None

    def volume_string(at: Path) -> str | None:
        current = None if should_stop() else volume_at(at)
        return str(current) if current is not None else None

    evidence, fingerprint = check_file(path, str(volume), volume_string, should_stop=should_stop,
                                       maximum_bytes=maximum_bytes)
    if evidence == FileEvidence.VERIFIED and fingerprint is not None and not should_stop():
        return volume, fingerprint
    return None


def capture_output_set(paths: list[str], primary: str, cancelled: Callable[[], bool], *,
                       volume_at: Callable[[Path], UUID | None] = macos_volume_at):
    """Capture a complete set under one byte/time budget, without following leaf symlinks."""
    if not 2 <= len(paths) <= 16 or len(set(paths)) != len(paths) or primary not in paths:
        return ()
    folder = Path(primary).parent
    deadline = time.monotonic() + 4
    def stop():
        return cancelled() or time.monotonic() >= deadline
    files = [Path(path) for path in paths]
    if any(not path.is_absolute() or ".." in path.parts or path.parent != folder or "\0" in raw
           or len(raw.encode("utf-8")) > 4096 or path.suffix.casefold() in {".part", ".ytdl", ".aria2"}
           for path, raw in zip(files, paths)):
        return ()
    try:
        output = []
        volume = None
        remaining = 64 * 1024 * 1024
        for path, raw in zip(files, paths):
            if stop() or remaining == 0:
                return ()
            captured = capture_completion_baseline(path, stop, volume_at=volume_at, maximum_bytes=remaining)
            if captured is None or (volume is not None and captured[0] != volume):
                return ()
            volume = captured[0]
            remaining -= captured[1].size
            output.append((raw, captured))
        if stop():
            return ()
        for path, (_, (_, fp)) in zip(files, output):
            if _stamp(path.lstat()) != (fp.device, fp.inode, fp.size, fp.modified_ns, fp.changed_ns):
                return ()
        return tuple(output) if not stop() else ()
    except (OSError, ValueError):
        return ()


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
