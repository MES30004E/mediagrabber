"""Exercise the real visible History consumer with persisted synthetic jobs."""
import pytest

from morgan_media_downloader.models import DownloadJob, DownloadOptions, JobStatus, MediaItem
from test_history_progress import window


@pytest.fixture(autouse=True)
def isolated_cache(tmp_path, monkeypatch):
    monkeypatch.setenv("MORGAN_CACHE_DIR", str(tmp_path / "cache"))


def test_visible_history_reads_rows_without_reconstructing_transfer_objects(window, monkeypatch):
    jobs = [DownloadJob(MediaItem(f"https://example.test/{i}", f"Item {i}"), DownloadOptions(),
        id=f"item-{i}", created_at=f"2026-01-01T00:00:00.{i:06d}") for i in range(800)]
    window.database.save_jobs(jobs); window.jobs = {job.id: job for job in jobs}
    calls = []
    for model in (DownloadJob, MediaItem, DownloadOptions):
        original = model.__init__
        def construct(instance, *args, _original=original, _name=model.__name__, **kwargs):
            calls.append(_name)
            _original(instance, *args, **kwargs)
        monkeypatch.setattr(model, "__init__", construct)
    window._refresh_history()
    assert window.history_table.rowCount() == 800
    assert window.history_table.item(0, 1).text() == "Item 799"
    assert calls == [], "Rendering seven columns must not reconstruct every full transfer record"
    target = jobs[0]; target.status = JobStatus.PAUSED; window._job_changed(target)
    window.history_filter.setCurrentText("Paused")
    assert window.history_table.rowCount() == 1
    assert window.history_table.item(0, 1).text() == "Item 0"
    assert window.history_table.item(0, 6).text() == "Paused"
    assert calls == []
