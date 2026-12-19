"""Actual scheduler capacity and immutable-admission contracts; no transfers."""
import copy
import sqlite3
from threading import Event
from pathlib import Path
from types import SimpleNamespace

import pytest

from morgan_media_downloader.models import DownloadJob, DownloadOptions, JobStatus, MediaItem
from morgan_media_downloader.archive_policy import Admission
from morgan_media_downloader.archive_lease import claim_archive_identity
from morgan_media_downloader.settings import AppSettings
from test_theme_ui import window


@pytest.fixture
def dispatch(window, monkeypatch):
    starts, writes, settings_copies, job_copies, routes, runtimes, activity = [], [], [], [], [], [], []
    original_copy = copy.deepcopy

    def snapshot(value, *args, **kwargs):
        if isinstance(value, AppSettings): settings_copies.append(value)
        if isinstance(value, DownloadJob): job_copies.append(value.id)
        return original_copy(value, *args, **kwargs)

    monkeypatch.setattr(copy, "deepcopy", snapshot)
    monkeypatch.setattr(window.task_manager, "start", lambda kind, operation, **kwargs: starts.append((kind, operation, kwargs)))
    monkeypatch.setattr(window.database, "save_job", lambda job: writes.append(job.id))
    monkeypatch.setattr(window, "_proxy", lambda: routes.append(True) or "synthetic-route")
    runtime = object()
    monkeypatch.setattr(window.runtime_manager, "snapshot", lambda: runtimes.append(True) or runtime)
    refresh = window._refresh_activity
    monkeypatch.setattr(window, "_refresh_activity", lambda: activity.append(True) or refresh())
    window.jobs = {}; window.active = {}
    window.settings.concurrent_downloads = 2; window.settings.torrent_max_active = 1
    try:
        yield SimpleNamespace(window=window, starts=starts, writes=writes,
            settings_copies=settings_copies, job_copies=job_copies, routes=routes,
            runtimes=runtimes, activity=activity, runtime=runtime)
    finally:
        window.active.clear(); window.jobs.clear()


def populate(state, kinds, *, active_media=0, active_torrents=0):
    jobs = []
    for index, kind in enumerate(["media"]*active_media + ["torrent"]*active_torrents + list(kinds)):
        job = DownloadJob(MediaItem(f"https://example.test/{index}", f"Fixture {index}"),
            DownloadOptions(authentication_mode="None"), id=f"fixture-{index}", kind=kind)
        if index < active_media + active_torrents:
            job.status = JobStatus.DOWNLOADING
            state.window.active[job.id] = "synthetic-owner-" + job.id
        jobs.append(job)
    state.window.jobs = {job.id: job for job in jobs}
    return jobs[active_media + active_torrents:]


@pytest.mark.parametrize("count", [800, 5000])
@pytest.mark.parametrize("kind", ["media", "torrent"])
@pytest.mark.parametrize("both_full", [False, True])
def test_full_kind_capacity_does_no_snapshot_route_runtime_or_write_work(dispatch, count, kind, both_full):
    media = 2 if kind == "media" or both_full else 0
    torrents = 1 if kind == "torrent" or both_full else 0
    waiting = populate(dispatch, [kind]*count, active_media=media, active_torrents=torrents)
    for _ in range(5): dispatch.window._dispatch()
    assert not dispatch.settings_copies and not dispatch.job_copies
    assert not dispatch.starts and not dispatch.writes and not dispatch.routes and not dispatch.runtimes
    assert len(dispatch.activity) == 5
    assert all(job.status == JobStatus.WAITING for job in waiting)


@pytest.mark.parametrize("kinds", [["media", "media", "torrent", "torrent"],
                                  ["torrent", "torrent", "media", "media"]])
def test_mixed_queue_retains_fifo_and_independent_type_budgets(dispatch, kinds):
    dispatch.window.settings.torrent_max_active = 2
    waiting = populate(dispatch, kinds, active_media=1, active_torrents=1)
    dispatch.window._dispatch()
    expected = [waiting[0].id, waiting[2].id]
    assert dispatch.writes == expected and dispatch.job_copies == expected
    assert len(dispatch.starts) == len(dispatch.settings_copies) == 2
    assert len(dispatch.routes) == len(dispatch.runtimes) == 1
    assert waiting[1].status == waiting[3].status == JobStatus.WAITING
    dispatch.window._dispatch()
    assert dispatch.writes == expected and len(dispatch.settings_copies) == 2


def test_admitted_workers_keep_independent_job_settings_route_and_runtime_snapshots(dispatch, monkeypatch):
    window = dispatch.window
    window.settings.authentication_mode = "None"
    waiting = populate(dispatch, ["media", "media", "torrent", "torrent"])
    received = []
    monkeypatch.setattr("morgan_media_downloader.ui._media_download_operation",
        lambda job, proxy, settings, runtime, cancel, progress, tor: received.append((job, settings, proxy, runtime)))
    monkeypatch.setattr("morgan_media_downloader.ui._torrent_download_operation",
        lambda job, settings, cancel, progress: received.append((job, settings, None, None)))
    window._dispatch()
    assert len(dispatch.settings_copies) == len(dispatch.job_copies) == len(dispatch.starts) == 3
    window.settings.authentication_mode = "Browser Cookies"
    waiting[0].item.title = "Changed after admission"
    for _, operation, _ in dispatch.starts: operation(None, None)
    assert len({id(settings) for _, settings, _, _ in received}) == 3
    assert all(settings.authentication_mode == "None" for _, settings, _, _ in received)
    assert received[0][0].item.title == "Fixture 0" and received[0][0] is not waiting[0]
    assert all(proxy == "synthetic-route" and runtime is dispatch.runtime for _, _, proxy, runtime in received[:2])
    assert waiting[3].status == JobStatus.WAITING


def test_busy_archive_identity_does_not_start_or_block_unrelated_jobs(dispatch):
    blocked, other = populate(dispatch, ["media", "media"])
    blocked.item.media_identity = "v1:youtube:abcdefghijk"
    lease = claim_archive_identity(dispatch.window.database.path, blocked.item.media_identity)
    try:
        dispatch.window._dispatch()
        assert dispatch.writes == [other.id]
        assert blocked.status == JobStatus.WAITING
    finally:
        lease.close()
    dispatch.window._dispatch()
    assert dispatch.writes == [other.id, blocked.id]
    assert claim_archive_identity(dispatch.window.database.path, blocked.item.media_identity) is None
    dispatch.window._job_finished(f"job-{blocked.id}")
    reacquired = claim_archive_identity(dispatch.window.database.path, blocked.item.media_identity)
    assert reacquired is not None
    reacquired.close()


def test_archive_decision_is_checked_again_under_transfer_lease(dispatch, monkeypatch):
    job = populate(dispatch, ["media"])[0]
    job.item.media_identity = "v1:youtube:abcdefghijk"
    monkeypatch.setattr("morgan_media_downloader.ui.check_archive_batch", lambda *a, **k: (Admission.EXISTING,))
    monkeypatch.setattr("morgan_media_downloader.ui._media_download_operation", lambda *a: pytest.fail("unexpected transfer"))
    dispatch.window._dispatch()
    _, operation, callbacks = dispatch.starts[0]
    result = operation(Event(), lambda _: None)
    assert result.status == JobStatus.PAUSED and "verified copy" in result.technical_details
    callbacks["on_result"](result)
    assert claim_archive_identity(dispatch.window.database.path, job.item.media_identity) is None
    callbacks["on_finished"](f"job-{job.id}")
    assert dispatch.window.jobs[job.id].status == JobStatus.PAUSED


def test_failed_dispatch_persistence_cannot_publish_active_ownership(dispatch, monkeypatch):
    job = populate(dispatch, ["media"])[0]
    before = job.to_dict()
    attempted = []

    def fail(staged):
        attempted.append(staged.status)
        raise sqlite3.OperationalError("synthetic disk error")

    monkeypatch.setattr(dispatch.window.database, "save_job", fail)
    dispatch.window._dispatch()
    assert attempted == [JobStatus.ANALYSING]
    assert job.to_dict() == before
    assert not dispatch.window.active
    assert not dispatch.starts
    assert "remains queued" in dispatch.window.statusBar().currentMessage()

    monkeypatch.setattr(dispatch.window.database, "save_job", lambda staged: dispatch.writes.append(staged.id))
    dispatch.window._dispatch()
    assert dispatch.writes == [job.id]
    assert job.status == JobStatus.ANALYSING
    assert list(dispatch.window.active) == [job.id]
    assert len(dispatch.starts) == 1


@pytest.mark.parametrize("rollback_fails", [False, True])
def test_refused_worker_start_has_no_phantom_owner(dispatch, monkeypatch, rollback_fails):
    job = populate(dispatch, ["media"])[0]
    writes = []

    def save(staged):
        writes.append(staged.status)
        if rollback_fails and len(writes) == 2:
            raise sqlite3.OperationalError("synthetic rollback failure")

    def refused(*args, **kwargs):
        raise RuntimeError("synthetic refused startup")

    monkeypatch.setattr(dispatch.window.database, "save_job", save)
    monkeypatch.setattr(dispatch.window.task_manager, "start", refused)
    dispatch.window._dispatch()
    assert writes == [JobStatus.ANALYSING, JobStatus.WAITING]
    assert not dispatch.window.active
    assert job.status == (JobStatus.INTERRUPTED if rollback_fails else JobStatus.WAITING)
    assert "Worker did not start" in dispatch.window.statusBar().currentMessage()


def test_worker_update_write_failure_does_not_publish_success(dispatch, monkeypatch):
    job = populate(dispatch, ["media"])[0]
    dispatch.window._dispatch()
    ownership = dispatch.window.active[job.id]
    result = copy.deepcopy(job)
    result.status = JobStatus.COMPLETED

    def fail(_job):
        raise sqlite3.OperationalError("synthetic result write failure")

    monkeypatch.setattr(dispatch.window.database, "save_job", fail)
    dispatch.window._job_changed(result)
    assert dispatch.window.jobs[job.id] is job
    assert job.status == JobStatus.ANALYSING
    assert dispatch.window.active[job.id] == ownership
    assert "last saved state was kept" in dispatch.window.statusBar().currentMessage()
    monkeypatch.setattr(dispatch.window.database, "save_job", lambda staged: dispatch.writes.append(staged.status))
    dispatch.window._job_finished(ownership)
    assert not dispatch.window.active
    assert job.status == JobStatus.INTERRUPTED
    assert dispatch.writes[-1] == JobStatus.INTERRUPTED


def test_only_owned_terminal_result_can_record_archive_candidate(dispatch, monkeypatch, tmp_path):
    job = populate(dispatch, ["media"])[0]
    key = "v1:youtube:AbCdEF123_-"
    job.item.media_identity = key
    dispatch.window._dispatch()
    callbacks = dispatch.starts[0][2]
    attempt = dispatch.window._dispatch_attempts[job.id]
    result = copy.deepcopy(job)
    result.status = JobStatus.COMPLETED
    result.output_file = str(tmp_path / "fixture.mp4")
    result.final_files = [result.output_file]
    result.resolved_media_identity = key
    archived = []
    monkeypatch.setattr(dispatch.window.database, "save_archive_completion",
                        lambda record, owner: archived.append((owner, record.output_file)))
    callbacks["on_progress"](copy.deepcopy(result))
    assert not archived
    assert dispatch.window.jobs[job.id].status == JobStatus.ANALYSING
    mismatch = copy.deepcopy(result)
    mismatch.resolved_media_identity = "v1:youtube:abcdefghijk"
    callbacks["on_result"](mismatch)
    assert not archived
    callbacks["on_result"](result)
    assert archived == [(attempt, result.output_file)]
    callbacks["on_finished"](dispatch.window.active[job.id])
    callbacks["on_result"](result)
    assert archived == [(attempt, result.output_file)]


def test_archive_review_confirms_once_and_does_not_queue_verified_or_offline_items(dispatch, monkeypatch, tmp_path):
    jobs = populate(dispatch, ["media"] * 4)
    for index, job in enumerate(jobs):
        job.item.media_identity = f"v1:youtube:{index:011d}"
        job.options.download_dir = str(tmp_path)
    dispatch.window.jobs = {}
    admitted, confirmations = [], []

    def confirm(message, ready, existing):
        confirmations.append((message, ready, existing))
        return "queue"

    monkeypatch.setattr(dispatch.window, "_archive_review_choice", confirm)
    monkeypatch.setattr(dispatch.window, "_persist_queued_jobs", admitted.extend)
    dispatch.window._archive_review_ready((
        jobs, (Admission.EXISTING, Admission.STORAGE_UNAVAILABLE, Admission.MISSING, Admission.NEW),
    ))
    assert admitted == jobs[2:]
    assert len(confirmations) == 1
    assert "Verified existing: 1" in confirmations[0][0]
    assert "Storage unavailable: 1" in confirmations[0][0]
    assert "file missing: 1" in confirmations[0][0]
    assert Path(jobs[2].options.download_dir).parent == tmp_path
    assert Path(jobs[2].options.download_dir).name.startswith("MediaGrabber-")
    assert str(tmp_path) == jobs[3].options.download_dir


def test_force_review_only_requeues_verified_copies_without_reusing_a_destination(dispatch, monkeypatch, tmp_path):
    jobs = populate(dispatch, ["media"] * 4)
    for index, job in enumerate(jobs):
        job.item.media_identity = f"v1:youtube:{index:011d}"
        job.options.download_dir = str(tmp_path)
    dispatch.window.jobs = {}
    admitted = []
    monkeypatch.setattr(dispatch.window, "_archive_review_choice", lambda *args: "force")
    monkeypatch.setattr(dispatch.window, "_persist_queued_jobs", admitted.extend)
    dispatch.window._archive_review_ready((
        jobs, (Admission.EXISTING, Admission.STORAGE_UNAVAILABLE, Admission.NEEDS_VERIFICATION, Admission.NEW),
    ))
    assert admitted == [jobs[0], jobs[3]]
    assert jobs[0].fresh_archive_destination
    assert jobs[0].options.protect_distinct_output
    assert Path(jobs[0].options.download_dir).parent == tmp_path
    assert not Path(jobs[0].options.download_dir).exists()


def test_archive_dialog_force_is_not_the_default_action(dispatch, monkeypatch):
    from PySide6.QtWidgets import QMessageBox

    snapshots = []

    def cancel(box):
        snapshots.append((box.defaultButton().text(), [button.text() for button in box.buttons()]))
        box.reject()
        return 0

    monkeypatch.setattr(QMessageBox, "exec", cancel)
    assert dispatch.window._archive_review_choice("Fixture", 1, 1) == "cancel"
    assert dispatch.window._archive_review_choice("Fixture", 0, 1) == "cancel"
    assert snapshots[0][0] == "Queue Ready Items"
    assert snapshots[1][0] != "Force Re-download Verified Copies"
    assert all("Force Re-download Verified Copies" in buttons for _, buttons in snapshots)


def test_rejected_media_route_does_not_snapshot_or_starve_torrent(dispatch, monkeypatch):
    waiting = populate(dispatch, ["media", "media", "torrent"])
    def reject(): raise ConnectionError("Synthetic route unavailable")
    monkeypatch.setattr(dispatch.window, "_proxy", reject)
    dispatch.window._dispatch()
    assert dispatch.writes == dispatch.job_copies == [waiting[2].id]
    assert len(dispatch.settings_copies) == len(dispatch.starts) == 1
    assert not dispatch.runtimes
    assert all(job.status == JobStatus.WAITING for job in waiting[:2])


def test_busy_batch_prevents_all_dispatch_work(dispatch, monkeypatch):
    populate(dispatch, ["media", "torrent"])
    # Restore the real QObject/service before the window fixture closes it.
    with monkeypatch.context() as patch:
        patch.setattr(dispatch.window, "queue_batch", SimpleNamespace(busy=True))
        dispatch.window._dispatch()
    assert not dispatch.starts and not dispatch.settings_copies and not dispatch.job_copies
    assert not dispatch.writes and not dispatch.routes and not dispatch.activity
