from pathlib import Path
from hashlib import sha256

import pytest

from morgan_media_downloader import archive_file
from uuid import uuid4


def test_completion_probe_binds_volume_and_refuses_cancelled_or_oversized_file(tmp_path):
    path = tmp_path / "media.mp4"
    path.write_bytes(b"verified")
    volume = uuid4()
    baseline = archive_file.capture_completion_baseline(path, lambda: False, volume_at=lambda _: volume)
    assert baseline is not None and baseline[0] == volume and baseline[1].size == 8
    assert archive_file.capture_completion_baseline(path, lambda: True, volume_at=lambda _: volume) is None
    with path.open("r+b") as handle:
        handle.truncate(64 * 1024 * 1024 + 1)
    assert archive_file.capture_completion_baseline(path, lambda: False, volume_at=lambda _: volume) is None
from morgan_media_downloader.archive_policy import FileEvidence


def mounted(_path):
    return "original-volume"


def test_first_probe_and_unchanged_metadata_avoid_repeat_reads(tmp_path, monkeypatch):
    path = tmp_path / "video.mp4"
    path.write_bytes(b"fixture media")
    status, fingerprint = archive_file.check_file(path, "original-volume", mounted)
    assert status == FileEvidence.VERIFIED
    assert fingerprint and len(fingerprint.sha256) == 64

    def forbidden(*_):
        pytest.fail("unchanged file should not be hashed again")

    monkeypatch.setattr(archive_file.os, "read", forbidden)
    assert archive_file.check_file(path, "original-volume", mounted, fingerprint) == (status, fingerprint)


def test_changed_metadata_rehashes_and_reports_replaced_content(tmp_path):
    path = tmp_path / "video.mp4"
    path.write_bytes(b"before")
    _, previous = archive_file.check_file(path, "original-volume", mounted)
    replaced = tmp_path / "replacement"
    replaced.write_bytes(b"after")
    replaced.replace(path)
    assert archive_file.check_file(path, "original-volume", mounted, previous) == (FileEvidence.CHANGED, None)
    assert path.read_bytes() == b"after"


def test_absence_requires_the_same_volume_throughout(tmp_path):
    path = tmp_path / "missing.mp4"
    assert archive_file.check_file(path, "original-volume", mounted) == (FileEvidence.MISSING, None)
    assert archive_file.check_file(path, "original-volume", lambda _: "replacement") == (FileEvidence.UNAVAILABLE, None)
    volumes = iter(["original-volume", None])
    assert archive_file.check_file(path, "original-volume", lambda _: next(volumes)) == (FileEvidence.UNAVAILABLE, None)


def test_link_and_permission_errors_are_not_missing(tmp_path, monkeypatch):
    path = tmp_path / "video.mp4"
    path.symlink_to(tmp_path / "missing")
    assert archive_file.check_file(path, "original-volume", mounted) == (FileEvidence.UNVERIFIED, None)
    def denied(_path):
        raise PermissionError

    monkeypatch.setattr(Path, "lstat", denied)
    assert archive_file.check_file(path, "original-volume", mounted) == (FileEvidence.UNVERIFIED, None)


def test_empty_output_is_not_verified(tmp_path):
    path = tmp_path / "output.mp4"
    path.touch()
    assert archive_file.check_file(path, "original-volume", mounted) == (FileEvidence.UNVERIFIED, None)


def test_replaced_path_during_read_is_not_verified_or_missing(tmp_path, monkeypatch):
    path = tmp_path / "video.mp4"
    path.write_bytes(b"before")
    original_read = archive_file.os.read

    def read_and_remove(fd, size):
        data = original_read(fd, size)
        if data:
            path.unlink()
        return data

    monkeypatch.setattr(archive_file.os, "read", read_and_remove)
    assert archive_file.check_file(path, "original-volume", mounted) == (FileEvidence.UNVERIFIED, None)


def test_relink_can_verify_an_exact_copy_on_another_volume(tmp_path):
    selected = tmp_path / "user-selected.mp4"
    selected.write_bytes(b"known output")
    digest = sha256(b"known output").hexdigest()
    status, evidence = archive_file.verify_relink(selected, "new-volume", lambda _: "new-volume", digest)
    assert status == FileEvidence.VERIFIED
    assert evidence.sha256 == digest
    assert selected.read_bytes() == b"known output"


def test_relink_rejects_different_bytes_without_changing_selected_file(tmp_path):
    selected = tmp_path / "user-selected.mp4"
    selected.write_bytes(b"other output")
    digest = sha256(b"known output").hexdigest()
    assert archive_file.verify_relink(selected, "new-volume", lambda _: "new-volume", digest) == (
        FileEvidence.CHANGED, None,
    )
    assert selected.read_bytes() == b"other output"


@pytest.mark.parametrize("digest", ["", "not a digest", "0" * 63])
def test_relink_without_valid_historical_digest_is_unverified(digest, tmp_path, monkeypatch):
    def forbidden(*args):
        pytest.fail("unverified legacy relink should not access disk")

    monkeypatch.setattr(archive_file, "check_file", forbidden)
    assert archive_file.verify_relink(tmp_path / "selected.mp4", "new-volume", mounted, digest) == (
        FileEvidence.UNVERIFIED, None,
    )
