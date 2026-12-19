"""Read-only batch classification; call from an owned background task."""
from collections.abc import Callable, Sequence, Set
from pathlib import Path
import time
from uuid import UUID

from .archive_file import check_file, macos_volume_at
from .archive_policy import Admission, BatchEntry, FileEvidence, plan_batch
from .database import Database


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
    identities = {entry.identity for entry in entries if entry.identity and entry.identity not in active}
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

    for location in database.archive_locations(identities):
        if cancelled():
            return None
        status = FileEvidence.UNVERIFIED
        if location.baseline is not None and probes < maximum_probes and not stop_probe():
            probes += 1
            baseline = location.baseline
            status, _ = check_file(Path(location.candidate.path), str(baseline.volume_id),
                                   volume_string, baseline.fingerprint, should_stop=stop_probe,
                                   maximum_bytes=64 * 1024 * 1024)
            if stop_probe():
                status = FileEvidence.UNVERIFIED
        evidence.setdefault(location.candidate.media_identity, []).append(status)
    if cancelled():
        return None
    return plan_batch(entries, evidence, active)
