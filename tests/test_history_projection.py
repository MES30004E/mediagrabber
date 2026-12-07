"""History display must preserve persisted semantics without full job allocation."""
import json
import sqlite3

import pytest

from morgan_media_downloader.database import Database
from morgan_media_downloader.models import DownloadJob, DownloadOptions, JobStatus, MediaItem


@pytest.fixture
def database(tmp_path):
    value = Database(tmp_path / "history.sqlite3")
    try:
        yield value
    finally:
        value.close()


def save_fixture(database, *, identity="one", title="Saved title", created="2026-01-02T03:04:05.123Z"):
    job = DownloadJob(MediaItem("https://example.test/source", title,
        original_url="https://example.test/original"), DownloadOptions(quality="720p"),
        id=identity, created_at=created, status=JobStatus.PAUSED, output_file="/fixture/final.mp4")
    database.save_job(job)
    return job


def test_display_rows_do_not_construct_full_jobs_but_full_history_still_can(database, monkeypatch):
    save_fixture(database)
    calls = []
    original = DownloadJob.from_dict
    def decode(value):
        calls.append(True)
        return original(value)
    monkeypatch.setattr(DownloadJob, "from_dict", decode)
    rows = database.search_history_rows()
    assert len(rows) == 1
    assert rows[0].job_id == "one"
    assert rows[0].created_at == "2026-01-02T03:04:05.123Z"
    assert rows[0].cells == ("2026-01-02 03:04:05", "Saved title",
        "https://example.test/original", "https://example.test/source", "/fixture/final.mp4", "720p", "Paused")
    assert calls == [], "Display reads must not reconstruct transfer/options objects"
    assert database.search_history()[0].item.title == "Saved title"
    assert calls == [True], "The full-record API remains available to action/recovery callers"


@pytest.mark.parametrize("query,status,expected", [
    ("", "All", ["two", "one"]), ("SAVED _", "All", ["two", "one"]),
    ("source", "Paused", ["one"]), ("final.mp4", "All", ["two", "one"]),
    ("original", "All", []), ("%", "Failed", ["two"]), ("absent", "All", []),
])
def test_projection_retains_sql_like_columns_status_and_order(database, query, status, expected):
    save_fixture(database, title="Saved A")
    other = save_fixture(database, identity="two", title="Saved B", created="2026-02-02T03:04:05Z")
    other.status = JobStatus.FAILED; database.save_job(other)
    assert [row.job_id for row in database.search_history_rows(query, status)] == expected


def test_projection_uses_payload_date_but_preserves_indexed_sort_date(database):
    first = save_fixture(database)
    save_fixture(database, identity="two", created="2026-02-02T03:04:05Z")
    first.created_at = "2026-03-02T03:04:05.999Z"
    first.options.audio_format = "MP3"
    database.save_job(first)
    rows = database.search_history_rows()
    assert [row.job_id for row in rows] == ["two", "one"]
    assert rows[1].created_at == "2026-03-02T03:04:05.999Z"
    assert rows[1].cells[0] == "2026-03-02 03:04:05"
    assert rows[1].cells[5] == "MP3"


def replace_payload(database, value):
    with database._connection:
        database._connection.execute("UPDATE jobs SET payload=? WHERE id='one'", (value,))


def test_legacy_optional_fields_get_existing_defaults_and_unknown_fields_are_ignored(database):
    save_fixture(database)
    replace_payload(database, json.dumps({"id": "one", "created_at": "2020-01-01T01:02:03Z",
        "item": {"title": "Legacy", "source_url": "legacy-source", "future": True},
        "options": {"future": True}, "status": "Completed", "future": True}))
    row = database.search_history_rows()[0]
    assert row.cells == ("2020-01-01 01:02:03", "Legacy", "", "legacy-source", "", "Best", "Completed")


def test_json_duplicate_keys_keep_python_last_value_semantics(database):
    save_fixture(database)
    payload = database._connection.execute("SELECT payload FROM jobs").fetchone()[0]
    replace_payload(database, payload.replace('"title": "Saved title"', '"title": "old", "title": "actual saved title"'))
    assert database.search_history_rows()[0].cells[1] == "actual saved title"


def test_complete_record_with_unknown_status_still_fails_on_fast_path(database):
    save_fixture(database)
    payload = json.loads(database._connection.execute("SELECT payload FROM jobs").fetchone()[0])
    payload["status"] = "INVALID"
    replace_payload(database, json.dumps(payload))
    with pytest.raises(ValueError): database.search_history_rows()
    with pytest.raises(ValueError): database.search_history()


@pytest.mark.parametrize("payload,error", [
    ("{broken", json.JSONDecodeError), ("null", TypeError), ("{}", KeyError),
    ('{"item":{},"options":{},"status":"Paused"}', TypeError),
    ('{"item":{"source_url":"x","title":"x"},"options":{},"status":"INVALID"}', ValueError),
])
def test_malformed_records_still_fail_visibly_instead_of_becoming_empty_history(database, payload, error):
    save_fixture(database); replace_payload(database, payload)
    with pytest.raises(error): database.search_history_rows()
    with pytest.raises(error): database.search_history()


def test_projection_reads_committed_database_not_live_jobs_or_a_stale_cache(database):
    job = save_fixture(database)
    old_row = database.search_history_rows()[0]
    job.item.title = "Unsaved title"
    assert database.search_history_rows()[0].cells[1] == "Saved title"
    with sqlite3.connect(database.path) as external:
        payload = json.loads(external.execute("SELECT payload FROM jobs").fetchone()[0])
        payload["item"]["title"] = "Externally saved title"
        external.execute("UPDATE jobs SET payload=?", (json.dumps(payload),))
    assert database.search_history_rows()[0].cells[1] == "Externally saved title"
    assert old_row.cells[1] == "Saved title"
    database.remove_job(job.id)
    assert database.search_history_rows() == []


def test_failed_batch_write_preserves_projection_and_full_record(database):
    job = save_fixture(database)
    job.item.title = "Must roll back"
    def failed_batch():
        yield job
        raise OSError("fixture transaction failure")
    with pytest.raises(OSError): database.save_jobs(failed_batch())
    assert database.search_history_rows()[0].cells[1] == "Saved title"
    assert database.search_history()[0].item.title == "Saved title"
