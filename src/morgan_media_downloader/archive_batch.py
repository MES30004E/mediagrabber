"""Archive admission and explicit relinking; call from an owned background task."""
from collections.abc import Callable, Sequence, Set
from pathlib import Path
import time
from uuid import UUID

from .archive_file import capture_completion_baseline, check_file, macos_volume_at
from .archive_policy import Admission, BatchEntry, FileEvidence, plan_batch
from .database import ArchiveCandidate, ArchiveFileBaseline, Database


def relink_archive_file(
    database: Database, candidate: ArchiveCandidate, selected: Path, *,
    volume_at: Callable[[Path], UUID | None] = macos_volume_at,
    cancelled: Callable[[], bool] = lambda: False,
) -> FileEvidence:
    """Verify one user-selected file off the UI thread; never copy or edit it."""
    if cancelled() or not database.valid_archive_relink_path(str(selected)):
        return FileEvidence.UNVERIFIED
    original = database.archive_baseline(candidate)
    if original is None:
        return FileEvidence.UNVERIFIED
    captured = capture_completion_baseline(selected, cancelled, volume_at=volume_at)
    if captured is None or cancelled():
        return FileEvidence.UNVERIFIED
    baseline = ArchiveFileBaseline(*captured)
    if (baseline.fingerprint.sha256 != original.fingerprint.sha256
            or baseline.fingerprint.size != original.fingerprint.size):
        return FileEvidence.CHANGED
    return (FileEvidence.VERIFIED if database.save_archive_relink(candidate, str(selected), baseline)
            else FileEvidence.UNVERIFIED)


def check_archive_batch(
    database: Database, entries: Sequence[BatchEntry], active: Set[str] = frozenset(), *,
    volume_at: Callable[[Path], UUID | None] = macos_volume_at,
    cancelled: Callable[[], bool] = lambda: False,
    maximum_probes: int = 32,
    maximum_seconds: float = 8,
) -> tuple[Admission, ...] | None:
    """Return suggestions, not authority to enqueue; cancellation returns no plan."""
    if cancelled():
        return None
    identities = dict.fromkeys(entry.identity for entry in entries if entry.identity and entry.identity not in active)
    evidence: dict[str, list[FileEvidence]] = {}
    probes = 0
    deadline = time.monotonic() + maximum_seconds

    def stop_probe() -> bool:
        return cancelled() or time.monotonic() >= deadline

    def volume_string(path: Path) -> str | None:
        if stop_probe():
            return None
        volume = volume_at(path)
        return str(volume) if volume is not None else None

    def probe(path: str, baseline: ArchiveFileBaseline | None, maximum_bytes: int = 64 * 1024 * 1024,
              *, rehash: bool = False) -> FileEvidence:
        nonlocal probes
        if baseline is None or probes >= maximum_probes or stop_probe():
            return FileEvidence.UNVERIFIED
        probes += 1
        if rehash:
            try:
                if Path(path).parent.resolve() != Path(path).parent:
                    return FileEvidence.UNVERIFIED
            except (OSError, RuntimeError):
                return FileEvidence.UNVERIFIED
        status, fingerprint = check_file(Path(path), str(baseline.volume_id), volume_string,
                                         None if rehash else baseline.fingerprint,
                                         should_stop=stop_probe, maximum_bytes=maximum_bytes)
        if status == FileEvidence.VERIFIED and rehash and (
                fingerprint is None or fingerprint.sha256 != baseline.fingerprint.sha256
                or fingerprint.size != baseline.fingerprint.size):
            return FileEvidence.CHANGED
        return FileEvidence.UNVERIFIED if stop_probe() else status

    def probe_set(files, *, rehash=False):
        outcomes = [probe(path, baseline, baseline.fingerprint.size, rehash=rehash) for path, baseline in files]
        if all(item == FileEvidence.VERIFIED for item in outcomes):
            return FileEvidence.VERIFIED
        if FileEvidence.UNAVAILABLE in outcomes:
            return FileEvidence.UNAVAILABLE
        if all(item == FileEvidence.MISSING for item in outcomes):
            return FileEvidence.MISSING
        return FileEvidence.UNVERIFIED

    candidates = database.archive_admission_locations(identities)
    for key in identities:
        if cancelled():
            return None
        if key not in candidates:
            continue
        locations, truncated = candidates[key]
        statuses = evidence[key] = [FileEvidence.UNVERIFIED] if truncated else []
        for location in locations:
            if location.files is not None:
                if location.output_relink is not None:
                    linked = probe_set(location.output_relink, rehash=True)
                    statuses.append(linked)
                    if linked == FileEvidence.VERIFIED:
                        break
                original = probe_set(location.files)
                statuses.append(original)
                if original == FileEvidence.VERIFIED:
                    break
                continue
            if location.relink is not None:
                linked = probe(*location.relink)
                statuses.append(linked)
                if linked == FileEvidence.VERIFIED:
                    break
            original = probe(location.candidate.path, location.baseline)
            statuses.append(original)
            if original == FileEvidence.VERIFIED:
                break
    if cancelled():
        return None
    return plan_batch(entries, evidence, active)
