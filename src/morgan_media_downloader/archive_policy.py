"""Side-effect-free duplicate decisions over already verified archive evidence."""
from collections.abc import Mapping, Sequence, Set
from dataclasses import dataclass
from enum import Enum


class FileEvidence(str, Enum):
    VERIFIED = "verified"
    MISSING = "missing"
    UNAVAILABLE = "unavailable"
    UNVERIFIED = "unverified"
    CHANGED = "changed"


class Admission(str, Enum):
    NEW = "new"
    EXISTING = "existing"
    MISSING = "missing"
    STORAGE_UNAVAILABLE = "storage_unavailable"
    NEEDS_VERIFICATION = "needs_verification"
    ALREADY_QUEUED = "already_queued"
    REPEATED = "repeated"
    IDENTITY_UNKNOWN = "identity_unknown"
    FORCED = "forced"


@dataclass(frozen=True, slots=True)
class BatchEntry:
    identity: str
    force: bool = False


def _classify(locations: Sequence[FileEvidence], force: bool) -> Admission:
    if not locations:
        return Admission.NEW
    if FileEvidence.VERIFIED in locations:
        return Admission.FORCED if force else Admission.EXISTING
    if FileEvidence.UNAVAILABLE in locations:
        return Admission.STORAGE_UNAVAILABLE
    if all(location == FileEvidence.MISSING for location in locations):
        return Admission.MISSING
    if force and all(location in (FileEvidence.CHANGED, FileEvidence.MISSING) for location in locations):
        return Admission.FORCED
    return Admission.NEEDS_VERIFICATION


def plan_batch(
    entries: Sequence[BatchEntry],
    evidence: Mapping[str, Sequence[FileEvidence]],
    active: Set[str] = frozenset(),
) -> tuple[Admission, ...]:
    """Return one result per input; only the first occurrence controls admission.

    Active identities always win over Force. Unknown IDs are never grouped.
    Force is a decision only: the actual admission layer must still revalidate
    storage and reserve a fresh destination before an overwrite-safe transfer.
    """
    seen: set[str] = set()
    result: list[Admission] = []
    for entry in entries:
        key = entry.identity
        if not key:
            result.append(Admission.IDENTITY_UNKNOWN)
        elif key in seen:
            result.append(Admission.REPEATED)
        else:
            seen.add(key)
            result.append(Admission.ALREADY_QUEUED if key in active
                          else _classify(evidence.get(key, ()), entry.force))
    return tuple(result)
