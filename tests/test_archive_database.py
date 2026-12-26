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


def test_multifile_completion_keeps_history_without_promoting_primary_only_evidence(tmp_path):
    volume = uuid4()
    output = tmp_path / "fixture.mp4"
    output.write_bytes(b"media")
    _, fingerprint = check_file(output, str(volume), lambda _: str(volume))
    job = completed_job(tmp_path)
    job.final_files.append(str(tmp_path / "fixture.en.vtt"))
    db = Database(tmp_path / "archive.sqlite3")
    try:
        db.save_archive_completion(job, uuid4(), baseline=ArchiveFileBaseline(volume, fingerprint))
        saved, = db.load_jobs()
        assert saved.final_files == job.final_files
        location, = db.archive_locations([job.item.media_identity])
        assert location.baseline is None
    finally:
        db.close()


def test_admission_lookup_keeps_four_recent_attempts_and_an_overflow_flag(tmp_path):
    db = Database(tmp_path / "archive.sqlite3")
    key = "v1:vimeo:123456789"
    other = "v1:youtube:abcdefghijk"
    try:
        attempts = []
        for index in range(17):
            job = completed_job(tmp_path / str(index), key)
            job.updated_at = "2026-12-19T00:00:00+00:00"
            attempt = uuid4()
            attempts.append(str(attempt))
            db.save_archive_completion(job, attempt)
        db.save_archive_completion(completed_job(tmp_path, other), uuid4())
        evidence = db.archive_admission_locations([key, key, other, "v1:vimeo:987654321"])
        locations, truncated = evidence[key]
        assert [location.candidate.attempt_id for location in locations] == attempts[-1:-5:-1]
        assert truncated
        assert len(evidence[other][0]) == 1 and evidence[other][1] is False
        assert "v1:vimeo:987654321" not in evidence
        assert len(db.archive_candidates([key])) == 17
    finally:
        db.close()


def test_large_admission_lookup_does_not_scan_all_attempts_for_one_identity(tmp_path):
    db = Database(tmp_path / "archive.sqlite3")
    key = "v1:vimeo:123456789"
    try:
        # Populate only the table this read consumes; no output files or jobs
        # are needed for a database lookup or the overflow sentinel.
        with db._connection:
            db._connection.executemany("INSERT INTO archive_candidates_v1 VALUES (?,?,?,?,?)", (
                (str(index), key, "fixture", "/fixture/video.mp4", "2026-12-19T00:00:00+00:00")
                for index in range(20_000)
            ))
        keys = [f"v1:youtube:{index:011d}" for index in range(4_999)] + [key]
        ticks = 0

        def interrupt_full_scan():
            nonlocal ticks
            ticks += 1
            return ticks > 200

        db._connection.set_progress_handler(interrupt_full_scan, 1_000)
        results = db.archive_admission_locations(keys)
        assert set(results) == {key}
        locations, truncated = results[key]
        assert truncated and [location.candidate.attempt_id for location in locations] == ["19999", "19998", "19997", "19996"]
    finally:
        db.close()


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
