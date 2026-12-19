from uuid import uuid4

from morgan_media_downloader.archive_batch import check_archive_batch
from morgan_media_downloader.archive_file import check_file
from morgan_media_downloader.archive_policy import Admission, BatchEntry, FileEvidence
from morgan_media_downloader.database import ArchiveFileBaseline, Database
from test_archive_database import completed_job


def test_batch_checks_only_matching_candidates_and_holds_when_budget_exhausted(tmp_path):
    db = Database(tmp_path / "archive.sqlite3")
    volume = uuid4()
    output = tmp_path / "fixture.mp4"
    output.write_bytes(b"same output")
    found, fingerprint = check_file(output, str(volume), lambda _: str(volume))
    assert found == FileEvidence.VERIFIED and fingerprint is not None
    job = completed_job(tmp_path)
    key = job.item.media_identity
    baseline = ArchiveFileBaseline(volume, fingerprint)
    db.save_archive_completion(job, uuid4(), baseline=baseline)
    db.save_archive_completion(completed_job(tmp_path, "v1:youtube:abcdefghijk"), uuid4())
    entries = [BatchEntry(key), BatchEntry(key), BatchEntry("v1:youtube:abcdefghijk"), BatchEntry("")]
    try:
        assert check_archive_batch(db, entries, volume_at=lambda _: volume) == (
            Admission.EXISTING, Admission.REPEATED, Admission.NEEDS_VERIFICATION, Admission.IDENTITY_UNKNOWN)
        assert check_archive_batch(db, entries, maximum_probes=0) == (
            Admission.NEEDS_VERIFICATION, Admission.REPEATED, Admission.NEEDS_VERIFICATION, Admission.IDENTITY_UNKNOWN)
        assert check_archive_batch(db, entries, active={key}, maximum_probes=0)[0] == Admission.ALREADY_QUEUED
        assert check_archive_batch(db, entries, cancelled=lambda: True) is None
        output.unlink()
        assert check_archive_batch(db, entries, volume_at=lambda _: volume)[0] == Admission.MISSING
        assert check_archive_batch(db, entries, volume_at=lambda _: None)[0] == Admission.STORAGE_UNAVAILABLE
    finally:
        db.close()
