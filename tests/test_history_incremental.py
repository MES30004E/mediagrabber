"""Visible history must not recreate unrelated cells on one metadata update."""
import copy

import pytest
from PySide6.QtCore import Qt
from PySide6.QtWidgets import QApplication, QLineEdit

from morgan_media_downloader.models import DownloadJob, DownloadOptions, JobStatus, MediaItem
from test_history_progress import window, jobs_in, watch_queries


@pytest.fixture(autouse=True)
def isolated_cache(tmp_path,monkeypatch):
    monkeypatch.setenv('MORGAN_CACHE_DIR',str(tmp_path/'cache'))


def cells(table):
    return {(r,c): table.item(r,c) for r in range(table.rowCount()) for c in range(table.columnCount())}


@pytest.mark.parametrize('count',[2,800])
def test_one_status_change_replaces_only_its_cell_and_preserves_other_selection(window,monkeypatch,count):
    jobs=[DownloadJob(MediaItem(f'https://example.test/{i}',f'Item {i}'),DownloadOptions(),
                      id=f'item-{i}',created_at=f'2026-01-01T00:00:00.{i:06d}',status=JobStatus.DOWNLOADING)
          for i in range(count)]
    window.jobs={job.id:job for job in jobs}; window.database.save_jobs(jobs)
    window._refresh_queue(); window._refresh_history()
    table=window.history_table; table.selectRow(0)
    selected=window._history_selected_job().id
    before=cells(table); writes=[]; original=table.setItem
    def record(row,column,item):
        writes.append((row,column)); original(row,column,item)
    monkeypatch.setattr(table,'setItem',record)
    target=copy.deepcopy(jobs[0]); target.status=JobStatus.PAUSED
    window._job_changed(target)
    assert writes==[(count-1,6)], 'A single saved status must not recreate all history cells'
    assert table.item(count-1,6).text()=='Paused'
    assert window._history_selected_job().id==selected
    assert all(table.item(*key) is item for key,item in before.items() if key!=(count-1,6))
    assert next(job for job in window.database.load_jobs() if job.id==target.id).status==JobStatus.PAUSED


def test_explicit_unchanged_refresh_reuses_visible_cells_but_reads_database(window,monkeypatch):
    jobs_in(window); before=cells(window.history_table); calls=watch_queries(window,monkeypatch)
    window._refresh_history()
    assert len(calls)==1
    assert all(window.history_table.item(*key) is item for key,item in before.items())


def test_equal_count_filter_swap_replaces_identity_and_every_display_cell(window):
    first,second=jobs_in(window)
    window.history_search.setText('Video 0')
    assert window.history_table.item(0,0).data(Qt.ItemDataRole.UserRole)==first.id
    window.history_search.setText('Video 1')
    assert window.history_table.rowCount()==1
    assert window.history_table.item(0,0).data(Qt.ItemDataRole.UserRole)==second.id
    assert window.history_table.item(0,1).text()=='Video 1'


def test_partial_render_failure_then_database_reversion_restores_all_cells(window,monkeypatch):
    first,_=jobs_in(window); target=copy.deepcopy(first)
    target.item.title='Temporary new title'; target.status=JobStatus.PAUSED
    original=window.history_table.setItem
    def fail_on_status(row,column,item):
        if column==6: raise RuntimeError('injected status cell failure')
        original(row,column,item)
    monkeypatch.setattr(window.history_table,'setItem',fail_on_status)
    with pytest.raises(RuntimeError,match='injected status cell failure'): window._job_changed(target)
    assert window._history_refresh_state.pending
    # First changed cell may already be visible. The last successful snapshot
    # cannot justify skipping it when the database returns to its older value.
    window.database.save_job(first)
    monkeypatch.setattr(window.history_table,'setItem',original)
    window._refresh_history()
    row=next(i for i in range(2) if window.history_table.item(i,0).data(Qt.ItemDataRole.UserRole)==first.id)
    assert window.history_table.item(row,1).text()=='Video 0'
    assert window.history_table.item(row,6).text()=='Downloading'
    assert not window._history_refresh_state.pending


def test_hidden_invalidation_releases_visible_snapshots_and_revisit_rebuilds(window):
    jobs_in(window)
    assert len(window._history_refresh_state.visible_rows)==2
    window.tabs.setCurrentIndex(1); window._refresh_history()
    assert window._history_refresh_state.visible_rows==()
    assert window.history_table.rowCount()==0
    window.tabs.setCurrentWidget(window.history_page)
    assert window.history_table.rowCount()==2
    assert window.history_table.item(0,1).text()=='Video 1'


def test_history_does_not_offer_unsaved_cell_edits(window):
    jobs_in(window); table=window.history_table
    table.setCurrentCell(0,1); table.setFocus()
    # Exercise the real delegate editor; the native macOS edit shortcut is not
    # necessarily F2, so a key-only test can pass without attempting an edit.
    table.editItem(table.item(0,1)); QApplication.processEvents()
    assert not any(editor.isVisible() for editor in table.findChildren(QLineEdit)), 'History has no save-edit path'
    assert table.item(0,1).text()=='Video 1'
    assert window.database.load_jobs()[1].item.title=='Video 1'
