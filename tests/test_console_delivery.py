"""Appending a signalled console event must not refilter all historical events."""
import pytest
from PySide6.QtCore import QSignalBlocker
from test_history_deferred import APP, window


@pytest.mark.parametrize("visible", [False, True])
@pytest.mark.parametrize("category", ["All", "Warnings", "Subtitles"])
@pytest.mark.parametrize("job_id", ["", "job-a"])
def test_live_console_delivery_filters_one_event_without_full_history_scan(window, monkeypatch, visible, category, job_id):
    store = window.console_store; store.clear()
    window.console_filter.setCurrentText(category)
    window.console_job_filter = job_id; window._refresh_console()
    if visible: window.tabs.setCurrentIndex(3)
    scans = []
    original = store.events
    monkeypatch.setattr(store, "events", lambda *args: scans.append(args) or original(*args))
    values = [("DOWNLOAD", "job-a", "info"), ("SUBTITLE", "job-a", "warning"),
              ("SUBTITLE", "job-b", "info"), ("APP", "job-b", "warning")]
    emitted = [store.append(source, f"event-{i} https://example.test/?token=private", key, level)
               for i,(source,key,level) in enumerate(values)]
    expected = [event for event in emitted if (not job_id or event.job_id == job_id) and
                (category == "All" or category == "Warnings" and event.level == "warning" or
                 category == "Subtitles" and event.category == "SUBTITLE")]
    assert window.console_view.toPlainText() == "\n".join(event.line for event in expected)
    assert "private" not in window.console_view.toPlainText()
    assert scans == [], "Each live event must be tested directly, without allocating/scanning console history"
    window._refresh_console()
    assert scans == [(category, job_id)], "Explicit filter refresh still uses the full retained snapshot"
    store.clear()
    assert not window.console_view.toPlainText()


def test_full_console_buffer_keeps_bounds_and_autoscroll_without_delivery_scan(window, monkeypatch):
    store = window.console_store
    with QSignalBlocker(store):
        store.clear()
        for i in range(store.limit): store.append("APP", f"old-{i}")
    window.tabs.setCurrentIndex(3); window._refresh_console(); APP.processEvents()
    scans = []
    original = store.events
    monkeypatch.setattr(store, "events", lambda *args: scans.append(args) or original(*args))
    for i in range(3): store.append("APP", f"new-{i}")
    assert scans == []
    assert len(original()) == store.limit
    assert window.console_view.document().blockCount() == store.limit
    assert window.console_view.toPlainText() == "\n".join(event.line for event in original())
    bar = window.console_view.verticalScrollBar()
    assert bar.value() == bar.maximum()
