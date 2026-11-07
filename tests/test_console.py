import os
import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from PySide6.QtWidgets import QApplication

from morgan_media_downloader.console import ConsoleStore


_APP = QApplication.instance() or QApplication([])


def test_console_is_bounded_filterable_job_specific_and_redacted():
    store = ConsoleStore(limit=3)
    store.append("APP", "start")
    store.append("YT-DLP", "https://cdn.test/file?token=secret", "job-a")
    store.append("SUBTITLE", "warning", "job-a", "warning")
    store.append("ERROR", "Authorization: hidden", "job-b", "error")
    assert len(store.events()) == 3
    assert store.events("Warnings", "job-a")[0].message == "warning"
    assert "secret" not in store.text() and "hidden" not in store.text()
    assert "[query redacted]" in store.text("yt-dlp", "job-a")


@pytest.mark.parametrize("category,expected", [
    ("All", [0,1,2,3,4,5]), ("aLL", [0,1,2,3,4,5]), ("App", [0]),
    ("yt-dlp", [1]), ("Subtitles", [2]), ("Thumbnail", [3]),
    ("Warnings", [1,3]), ("Errors", [2,5]), ("aria2", [4]),
    ("FFPROBE", [5]), ("Custom", []), (" All ", []),
])
@pytest.mark.parametrize("job_id", ["", "job-a", "JOB-A"])
def test_console_filter_preserves_category_alias_level_and_exact_job_semantics(category, expected, job_id):
    store = ConsoleStore()
    values = [("APP", "job-a", "info"), ("YT-DLP", "job-a", "WARNING"),
              ("SUBTITLE", "job-b", "ERROR"), ("THUMBNAIL", "job-b", "warning"),
              ("ARIA2", "job-a", "info"), ("FFPROBE", "job-a", "error")]
    events = [store.append(source, str(i), key, level) for i,(source,key,level) in enumerate(values)]
    assert store.events(category, job_id) == [events[i] for i in expected if not job_id or events[i].job_id == job_id]
