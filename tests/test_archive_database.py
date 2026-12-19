from dataclasses import replace
from uuid import uuid4

import pytest

from morgan_media_downloader.archive_file import check_file
from morgan_media_downloader.archive_policy import FileEvidence
from morgan_media_downloader.database import ArchiveFileBaseline, Database
from morgan_media_downloader.models import DownloadJob, DownloadOptions, JobStatus, MediaItem


def completed_job(tmp_path, identity="v1:youtube:AbCdEF123_-"):
    output = str(tmp_path / "fixture.mp4")
    return DownloadJob(MediaItem("https://example.test/video", "Fixture", media_identity=identity),
                       DownloadOptions(), status=JobStatus.COMPLETED, output_file=output,
                       final_files=[output])


def test_candidate_is_idempotent_persistent_and_independent_of_queue(tmp_path):
    path = tmp_path / "downloads.sqlite3"
    db = Database(path)
    job = completed_job(tmp_path)
    attempt = uuid4()
    try:
        db.save_archive_completion(job, attempt)
        db.save_archive_completion(job, attempt)
        assert len(db.load_jobs()) == 1
        db.clear_completed()
        db.save_archive_completion(job, attempt)
        assert db.load_jobs() == []
    finally:
        db.close()
    db = Database(path)
    try:
        records = db.archive_candidates([job.item.media_identity])
        assert len(records) == 1
        assert records[0].attempt_id == str(attempt)
        assert records[0].job_id == job.id
        assert records[0].path == job.output_file
    finally:
        db.close()


def test_conflicting_attempt_rolls_back_job_update_without_replacing_candidate(tmp_path):
    db = Database(tmp_path / "jobs.sqlite3")
    job = completed_job(tmp_path)
    attempt = uuid4()
    try:
        db.save_archive_completion(job, attempt)
        original = job.output_file
        job.output_file = str(tmp_path / "different.mp4")
        job.final_files = [job.output_file]
        with pytest.raises(ValueError, match="attempt"):
            db.save_archive_completion(job, attempt)
        assert db.load_jobs()[0].output_file == original
        assert db.archive_candidates([job.item.media_identity])[0].path == original
    finally:
        db.close()


@pytest.mark.parametrize("invalid", ["no identity", "raw URL identity", "partial path", "failed"])
def test_no_candidate_for_unqualified_completion(tmp_path, invalid):
    db = Database(tmp_path / "jobs.sqlite3")
    job = completed_job(tmp_path)
    if invalid == "no identity":
        job.item.media_identity = ""
    elif invalid == "raw URL identity":
        job.item.media_identity = "https://example.test/not-a-media-key"
    elif invalid == "partial path":
        job.final_files = []
    else:
        job.status = JobStatus.FAILED
    try:
        with pytest.raises(ValueError):
            db.save_archive_completion(job, uuid4())
        assert not db.load_jobs()
        assert not db.archive_candidates(["v1:youtube:AbCdEF123_-"])
    finally:
        db.close()


def test_lookup_is_batched_and_does_not_duplicate_results(tmp_path):
    db = Database(tmp_path / "jobs.sqlite3")
    job = completed_job(tmp_path)
    try:
        db.save_archive_completion(job, uuid4())
        keys = [f"other:{i}" for i in range(5000)]
        keys.insert(10, job.item.media_identity)
        keys.append(job.item.media_identity)
        assert len(db.archive_candidates(keys)) == 1
        statements = []
        db._connection.set_trace_callback(statements.append)
        locations = db.archive_locations(keys)
        assert len(locations) == 1 and locations[0].baseline is None
        assert len(statements) == 13
    finally:
        db.close()


def test_job_serialization_failure_rolls_back_inserted_archive_candidate(tmp_path, monkeypatch):
    db = Database(tmp_path / "jobs.sqlite3")
    job = completed_job(tmp_path)

    def fail():
        raise RuntimeError("serialization fixture")

    monkeypatch.setattr(job, "to_dict", fail)
    try:
        with pytest.raises(RuntimeError, match="serialization fixture"):
            db.save_archive_completion(job, uuid4())
        assert not db.load_jobs()
        assert not db.archive_candidates([job.item.media_identity])
    finally:
        db.close()


def test_baseline_is_bound_to_exact_attempt_and_immutable_after_queue_clear(tmp_path):
    path = tmp_path / "archive.sqlite3"
    db = Database(path)
    job = completed_job(tmp_path)
    output = tmp_path / "fixture.mp4"
    output.write_bytes(b"original")
    volume = uuid4()
    verdict, fingerprint = check_file(output, str(volume), lambda _: str(volume))
    assert verdict == FileEvidence.VERIFIED and fingerprint is not None
    baseline = ArchiveFileBaseline(volume, fingerprint)
    try:
        db.save_archive_completion(job, uuid4())
        candidate, = db.archive_candidates([job.item.media_identity])
        assert db.archive_baseline(candidate) is None
        wrong = replace(candidate, path=str(tmp_path / "other.mp4"))
        assert not db.save_archive_baseline(wrong, baseline)
        assert db.save_archive_baseline(candidate, baseline)
        assert not db.save_archive_baseline(candidate, replace(baseline, volume_id=uuid4()))
        db.clear_completed()
        assert not db.load_jobs()
    finally:
        db.close()
    reopened = Database(path)
    try:
        assert reopened.archive_baseline(candidate) == baseline
        assert reopened.archive_baseline(wrong) is None
        assert output.read_bytes() == b"original"
    finally:
        reopened.close()


def test_terminal_candidate_and_optional_baseline_commit_together(tmp_path):
    db = Database(tmp_path / "archive.sqlite3")
    job = completed_job(tmp_path)
    volume = uuid4()
    output = tmp_path / "fixture.mp4"
    output.write_bytes(b"example")
    _, fingerprint = check_file(output, str(volume), lambda _: str(volume))
    assert fingerprint is not None
    baseline = ArchiveFileBaseline(volume, fingerprint)
    try:
        with pytest.raises(ValueError, match="baseline"):
            db.save_archive_completion(job, uuid4(), baseline=replace(baseline, fingerprint=replace(fingerprint, sha256="bad")))
        assert not db.load_jobs()
        assert not db.archive_candidates([job.item.media_identity])
        db.save_archive_completion(job, uuid4(), baseline=baseline)
        candidate, = db.archive_candidates([job.item.media_identity])
        assert db.archive_baseline(candidate) == baseline
    finally:
        db.close()
