from collections import Counter

import pytest

from morgan_media_downloader.archive_policy import (
    Admission, BatchEntry, FileEvidence, plan_batch,
)


@pytest.mark.parametrize(("evidence", "expected"), [
    ((), Admission.NEW),
    ((FileEvidence.VERIFIED, FileEvidence.UNAVAILABLE), Admission.EXISTING),
    ((FileEvidence.MISSING, FileEvidence.MISSING), Admission.MISSING),
    ((FileEvidence.MISSING, FileEvidence.UNAVAILABLE), Admission.STORAGE_UNAVAILABLE),
    ((FileEvidence.MISSING, FileEvidence.UNVERIFIED), Admission.NEEDS_VERIFICATION),
    ((FileEvidence.CHANGED, FileEvidence.MISSING), Admission.NEEDS_VERIFICATION),
    ((FileEvidence.CHANGED, FileEvidence.UNAVAILABLE), Admission.STORAGE_UNAVAILABLE),
])
def test_multiple_historical_locations(evidence, expected):
    assert plan_batch([BatchEntry("media")], {"media": evidence}) == (expected,)


def test_force_is_explicit_row_scoped_and_cannot_duplicate_active_jobs():
    rows = [BatchEntry("existing"), BatchEntry("forced", force=True),
            BatchEntry("forced"), BatchEntry("active", force=True),
            BatchEntry("unavailable", force=True)]
    evidence = {"existing": (FileEvidence.VERIFIED,), "forced": (FileEvidence.VERIFIED,),
                "unavailable": (FileEvidence.UNAVAILABLE,)}
    assert plan_batch(rows, evidence, {"active"}) == (
        Admission.EXISTING, Admission.FORCED, Admission.REPEATED, Admission.ALREADY_QUEUED,
        Admission.STORAGE_UNAVAILABLE,
    )


def test_duplicate_preflight_does_not_merge_unknown_identities_or_erase_row_order():
    rows = [BatchEntry(identity) for identity in ("", "video", "Video", "", "video")]
    assert plan_batch(rows, {}) == (Admission.IDENTITY_UNKNOWN, Admission.NEW, Admission.NEW,
                                    Admission.IDENTITY_UNKNOWN, Admission.REPEATED)


def test_force_can_request_new_copy_of_changed_file_but_does_not_override_uncertainty():
    rows = [BatchEntry("changed", force=True), BatchEntry("uncertain", force=True)]
    evidence = {"changed": (FileEvidence.CHANGED,), "uncertain": (FileEvidence.UNVERIFIED,)}
    assert plan_batch(rows, evidence) == (Admission.FORCED, Admission.NEEDS_VERIFICATION)


def test_large_batch_applies_one_lookup_per_distinct_inactive_identity():
    class ReadCounter(dict):
        reads = Counter()

        def get(self, key, default=None):
            self.reads[key] += 1
            return super().get(key, default)

    evidence = ReadCounter()
    rows = [BatchEntry(str(i % 2000)) for i in range(5000)]
    result = plan_batch(rows, evidence)
    assert Counter(result) == {Admission.NEW: 2000, Admission.REPEATED: 3000}
    assert len(evidence.reads) == 2000
    assert set(evidence.reads.values()) == {1}
