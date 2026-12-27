from uuid import uuid4

from dataclasses import replace
from pathlib import Path

import pytest

from morgan_media_downloader.archive_batch import check_archive_batch, relink_archive_file
from morgan_media_downloader.archive_file import check_file
from morgan_media_downloader.archive_policy import Admission, BatchEntry, FileEvidence
from morgan_media_downloader.database import ArchiveFileBaseline, Database
from test_archive_database import completed_job


def test_complete_manifest_survives_reopen_and_requires_every_output(tmp_path):
    path = tmp_path / "archive.sqlite3"
    db = Database(path)
    volume = uuid4()
    media = tmp_path / "fixture.mp4"
    sidecar = tmp_path / "fixture.en.vtt"
    job = completed_job(tmp_path)
    job.final_files.append(str(sidecar))
    entries = [BatchEntry(job.item.media_identity)]
    evidence = []
    try:
        for output in (media, sidecar):
            output.write_bytes(b"synthetic data")
            _, fingerprint = check_file(output, str(volume), lambda _: str(volume))
            evidence.append((str(output), ArchiveFileBaseline(volume, fingerprint)))
        db.save_archive_completion(job, uuid4(), files=tuple(evidence))
    finally:
        db.close()
    db = Database(path)
    try:
        mounted = lambda _: volume
        candidate, = db.archive_candidates([job.item.media_identity])
        assert not db.save_archive_baseline(candidate, evidence[0][1])
        assert db.archive_baseline(candidate) is None
        assert check_archive_batch(db, entries, volume_at=mounted) == (Admission.EXISTING,)
        assert check_archive_batch(db, entries, volume_at=mounted, maximum_probes=1) == (Admission.NEEDS_VERIFICATION,)
        sidecar.write_bytes(b"different data")
        assert check_archive_batch(db, entries, volume_at=mounted) == (Admission.NEEDS_VERIFICATION,)
        sidecar.unlink()
        assert check_archive_batch(db, entries, volume_at=mounted) == (Admission.NEEDS_VERIFICATION,)
        assert check_archive_batch(db, entries, volume_at=lambda _: None) == (Admission.STORAGE_UNAVAILABLE,)
        media.unlink()
        assert check_archive_batch(db, entries, volume_at=mounted) == (Admission.MISSING,)
        assert len(db.archive_candidates([job.item.media_identity])) == 1
        with db._connection:
            db._connection.execute("UPDATE archive_output_sets_v1 SET files='[]'")
        assert check_archive_batch(db, entries, volume_at=mounted) == (Admission.NEEDS_VERIFICATION,)
    finally:
        db.close()


def test_shared_folder_relink_prefers_verified_replacement_without_dropping_original(tmp_path):
    path = tmp_path / "archive.sqlite3"
    db = Database(path)
    original_volume, replacement_volume = uuid4(), uuid4()
    relocated = tmp_path / "relocated"
    relocated.mkdir()
    job = completed_job(tmp_path)
    job.final_files.append(str(tmp_path / "fixture.en.vtt"))
    attempt = uuid4()
    manifest = []
    for file in map(Path, job.final_files):
        file.write_bytes(b"fixture")
        _, fingerprint = check_file(file, str(original_volume), lambda _: str(original_volume))
        manifest.append((str(file), ArchiveFileBaseline(original_volume, fingerprint)))
    try:
        db.save_archive_completion(job, attempt, files=tuple(manifest))
        for file in map(Path, job.final_files):
            file.rename(relocated / file.name)
        # Use the public SQLite contract written by native History.
        with db._connection:
            db._connection.execute("INSERT INTO archive_output_relinks_v1 VALUES (?,?,?)",
                                   (str(attempt), str(relocated), str(replacement_volume)))
        entries = [BatchEntry(job.item.media_identity)]
        def mounted(file):
            return replacement_volume if file.parent == relocated else original_volume
        assert check_archive_batch(db, entries, volume_at=mounted) == (Admission.EXISTING,)
        assert check_archive_batch(db, entries, volume_at=lambda file: None if file.parent == relocated else original_volume) == (
            Admission.STORAGE_UNAVAILABLE,)
        (relocated / "fixture.en.vtt").write_bytes(b"changed")  # Same size; digest must still be checked.
        assert check_archive_batch(db, entries, volume_at=mounted) == (Admission.NEEDS_VERIFICATION,)
        (relocated / "fixture.en.vtt").unlink()
        assert check_archive_batch(db, entries, volume_at=mounted) == (Admission.NEEDS_VERIFICATION,)
        for file in map(Path, job.final_files):
            file.write_bytes(b"fixture")
        assert check_archive_batch(db, entries, volume_at=mounted) == (Admission.EXISTING,)
        assert db.archive_locations([job.item.media_identity])[0].files == tuple(manifest)
    finally:
        db.close()


@pytest.mark.parametrize("count,expected", [(4, Admission.MISSING), (5, Admission.NEEDS_VERIFICATION)])
def test_batch_never_calls_unchecked_older_attempts_deleted(tmp_path, count, expected):
    db = Database(tmp_path / "archive.sqlite3")
    volume = uuid4()
    key = "v1:vimeo:123456789"
    try:
        for index in range(count):
            folder = tmp_path / str(index)
            folder.mkdir()
            job = completed_job(folder, key)
            output = folder / "fixture.mp4"
            output.write_bytes(b"synthetic media")
            _, fingerprint = check_file(output, str(volume), lambda _: str(volume))
            db.save_archive_completion(job, uuid4(), baseline=ArchiveFileBaseline(volume, fingerprint))
            output.unlink()
        assert check_archive_batch(db, [BatchEntry(key)], volume_at=lambda _: volume) == (expected,)
        assert check_archive_batch(db, [BatchEntry(key)], volume_at=lambda _: None) == (Admission.STORAGE_UNAVAILABLE,)
        assert len(db.archive_candidates([key])) == count
    finally:
        db.close()


def test_batch_checks_newest_copy_first_and_stops_after_verified_evidence(tmp_path):
    db = Database(tmp_path / "archive.sqlite3")
    volume = uuid4()
    key = "v1:vimeo:123456789"
    checked = []
    try:
        for index in range(10):
            folder = tmp_path / str(index)
            folder.mkdir()
            job = completed_job(folder, key)
            output = folder / "fixture.mp4"
            output.write_bytes(b"synthetic media")
            _, fingerprint = check_file(output, str(volume), lambda _: str(volume))
            db.save_archive_completion(job, uuid4(), baseline=ArchiveFileBaseline(volume, fingerprint))
            if index != 9:
                output.unlink()

        def mounted(path):
            checked.append(path)
            return volume

        assert check_archive_batch(db, [BatchEntry(key)], volume_at=mounted, maximum_probes=1) == (Admission.EXISTING,)
        assert checked and set(checked) == {tmp_path / "9/fixture.mp4"}
    finally:
        db.close()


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


def test_explicit_relink_reopens_and_preserves_original_evidence(tmp_path):
    database_path = tmp_path / "archive.sqlite3"
    db = Database(database_path)
    original_volume, linked_volume = uuid4(), uuid4()
    original = tmp_path / "fixture.mp4"
    original.write_bytes(b"original media")
    _, fingerprint = check_file(original, str(original_volume), lambda _: str(original_volume))
    job = completed_job(tmp_path)
    key = job.item.media_identity
    original_baseline = ArchiveFileBaseline(original_volume, fingerprint)
    db.save_archive_completion(job, uuid4(), baseline=original_baseline)
    candidate, = db.archive_candidates([key])

    linked = tmp_path / "moved.mp4"
    original.rename(linked)
    wrong = tmp_path / "wrong.mp4"
    wrong.write_bytes(b"different med!")
    symlink = tmp_path / "alias.mp4"
    symlink.symlink_to(linked)
    partial = tmp_path / "partial.part"
    partial.write_bytes(linked.read_bytes())

    def volume_at(path):
        return original_volume if path == original else linked_volume

    try:
        assert relink_archive_file(db, candidate, linked, volume_at=volume_at,
                                   cancelled=lambda: True) == FileEvidence.UNVERIFIED
        assert relink_archive_file(db, replace(candidate, job_id="unknown"), linked,
                                   volume_at=volume_at) == FileEvidence.UNVERIFIED
        assert relink_archive_file(db, candidate, wrong, volume_at=volume_at) == FileEvidence.CHANGED
        assert relink_archive_file(db, candidate, symlink, volume_at=volume_at) == FileEvidence.UNVERIFIED
        assert relink_archive_file(db, candidate, partial, volume_at=volume_at) == FileEvidence.UNVERIFIED
        assert db.archive_locations([key])[0].relink is None
        assert relink_archive_file(db, candidate, linked, volume_at=volume_at) == FileEvidence.VERIFIED
        assert relink_archive_file(db, candidate, wrong, volume_at=volume_at) == FileEvidence.CHANGED
        assert linked.read_bytes() == b"original media" and not original.exists()
    finally:
        db.close()

    db = Database(database_path)
    try:
        row, = db.archive_locations([key])
        assert row.candidate == candidate and row.baseline == original_baseline
        assert row.relink is not None and row.relink[0] == str(linked)
        assert row.relink[1].volume_id == linked_volume
        entries = [BatchEntry(key)]
        assert check_archive_batch(db, entries, volume_at=volume_at, maximum_probes=1) == (Admission.EXISTING,)
        assert check_archive_batch(db, entries, volume_at=lambda p: original_volume if p == original else None) == (
            Admission.STORAGE_UNAVAILABLE,)
        linked.unlink()
        assert check_archive_batch(db, entries, volume_at=volume_at) == (Admission.MISSING,)
        assert check_archive_batch(db, entries, volume_at=volume_at, maximum_probes=1) == (
            Admission.NEEDS_VERIFICATION,)
        original.write_bytes(b"original media")
        assert check_archive_batch(db, entries, volume_at=volume_at) == (Admission.EXISTING,)
    finally:
        db.close()
