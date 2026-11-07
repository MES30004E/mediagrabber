"""Torrent dedup markers follow live queue ownership, not unbounded past IDs."""
import copy

import pytest

from morgan_media_downloader.file_removal import FileRemovalResult
from morgan_media_downloader.models import DownloadJob, DownloadOptions, JobStatus, MediaItem
from test_history_deferred import window


def torrent(window, name):
    job = DownloadJob(MediaItem(f"https://example.test/{name}", name),
                      DownloadOptions(authentication_mode="None"), kind="torrent",
                      status=JobStatus.PAUSED, progress=25)
    window._job_changed(job)
    return job


def test_repeated_small_removal_releases_only_removed_markers_and_keeps_console(window):
    retained = torrent(window, "retained")
    seen = []
    for cycle in range(5):
        job = torrent(window, str(cycle)); seen.append(job.id)
        window._job_changed(job)
        assert len(window.console_store.events("ARIA2", job.id)) == 1
        window._remove_jobs([job], lambda _: "list")
        assert set(window._last_aria_console) == {retained.id}
        assert set(window.jobs) == {retained.id}
    assert len(window.console_store.events("ARIA2")) == 6
    assert all(len(window.console_store.events("ARIA2", key)) == 1 for key in seen)


def test_mixed_slice_keeps_active_rejected_and_changed_scope_until_actual_removal(window, monkeypatch):
    inactive, active, rejected, other = [torrent(window, name) for name in ("inactive", "active", "rejected", "other")]
    window.active.update({active.id: "job-" + active.id, rejected.id: "job-" + rejected.id})
    monkeypatch.setattr(window.task_manager, "cancel", lambda key: key == "job-" + active.id)
    window._removal_eligibility[other.id] = lambda _: False
    try:
        outcome = window._remove_queue_slice([inactive.id, active.id, rejected.id, other.id])
        assert (outcome.completed, outcome.failed, outcome.skipped, outcome.waiting) == (1, 1, 1, (active.id,))
        assert set(window._last_aria_console) == {active.id, rejected.id, other.id}
        window._job_finished("job-" + active.id)
        assert set(window._last_aria_console) == {rejected.id, other.id}
        assert set(window.jobs) == {rejected.id, other.id}
    finally:
        window.active.clear()


@pytest.mark.parametrize("batch", [False, True])
def test_database_failure_keeps_existing_job_markers(window, monkeypatch, batch):
    jobs = [torrent(window, name) for name in ("one", "two")]
    before = dict(window._last_aria_console)
    def fail(_): raise OSError("synthetic removal failure")
    monkeypatch.setattr(window.database, "remove_jobs" if batch else "remove_job", fail)
    with pytest.raises(OSError, match="synthetic removal failure"):
        if batch: window._remove_queue_slice([job.id for job in jobs])
        else: window._remove_job(jobs[0], False)
    assert window._last_aria_console == before
    assert set(window.jobs) == set(before)
    assert {job.id for job in window.database.load_jobs()} == set(before)


@pytest.mark.parametrize("database_failure", [False, True])
def test_cleanup_completion_prunes_only_successfully_removed_entries(window, monkeypatch, database_failure):
    success, failed, missing, unrelated = [torrent(window, name) for name in ("success", "failed", "missing", "unrelated")]
    before = dict(window._last_aria_console)
    window._delete_slice_ids = (success.id, failed.id, missing.id)
    if database_failure:
        def fail(_): raise OSError("synthetic post-cleanup database failure")
        monkeypatch.setattr(window.database, "remove_jobs", fail)
    window._file_cleanup_finished((FileRemovalResult(success.id), FileRemovalResult(failed.id, error="synthetic cleanup failure")))
    expected = before if database_failure else {key: value for key, value in before.items() if key != success.id}
    assert window._last_aria_console == expected
    assert set(window.jobs) == set(expected)
    assert {job.id for job in window.database.load_jobs()} == set(expected)
    assert len(window.console_store.events("ARIA2")) == 4


def test_same_id_readded_before_refresh_logs_first_event_again(window):
    job = torrent(window, "readded"); again = copy.deepcopy(job)
    window._remove_job(job, False)
    window._job_changed(again)
    window._job_changed(again)
    assert len(window.console_store.events("ARIA2", job.id)) == 2


@pytest.mark.parametrize("path", ["single", "slice", "cleanup"])
def test_removal_without_prior_torrent_console_cache_is_safe(window, path):
    job = DownloadJob(MediaItem("https://example.test/no-progress", "No progress"), DownloadOptions())
    window.jobs[job.id] = job; window.database.save_job(job)
    assert not hasattr(window, "_last_aria_console")
    if path == "single": window._remove_job(job, False)
    elif path == "slice": window._remove_queue_slice([job.id])
    else:
        window._delete_slice_ids = (job.id,)
        window._file_cleanup_finished((FileRemovalResult(job.id),))
    assert not window.jobs and not window.database.load_jobs()
