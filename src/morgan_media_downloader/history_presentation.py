"""Immutable history presentation snapshots, owned by the GUI; no I/O or Qt."""
from __future__ import annotations

from collections.abc import Collection, Iterable
from dataclasses import dataclass
from typing import Any

from .models import DownloadJob, JobStatus


@dataclass(frozen=True)
class HistoryRow:
    job_id: str
    created_at: str
    cells: tuple[str, ...]


def history_row(job: DownloadJob) -> HistoryRow:
    return _display_row(job.id, job.created_at, job.item.title, job.item.original_url,
                        job.item.source_url, job.output_file, job.options.audio_format,
                        job.options.quality, job.status.value)


def _display_row(job_id: str, created_at: str, title: str, original_url: str,
                 source_url: str, output_file: str, audio_format: str, quality: str,
                 status: str) -> HistoryRow:
    return HistoryRow(job_id, created_at, (
        created_at[:19].replace("T", " "), title, original_url, source_url, output_file,
        audio_format if audio_format != "Original/best audio" else quality, status,
    ))


def history_row_from_record(value: Any) -> HistoryRow:
    """Project current saved records without reconstructing transfer state.

    Legacy/nonstandard records retain the full decoder's defaults and errors.
    The caller uses Python JSON decoding, including its duplicate-key semantics.
    """
    if isinstance(value, dict):
        item, options = value.get("item"), value.get("options")
        if isinstance(item, dict) and isinstance(options, dict):
            fields = (value.get("id"), value.get("created_at"), item.get("title"),
                      item.get("original_url"), item.get("source_url"), value.get("output_file"),
                      options.get("audio_format"), options.get("quality"), value.get("status"))
            if all(isinstance(field, str) for field in fields):
                # The full decoder rejects unknown status values too.
                JobStatus(fields[-1])
                return _display_row(*fields)
    return history_row(DownloadJob.from_dict(value))


class HistoryRefreshState:
    """Remember only rows actually read from the DB or successfully persisted.

    Hidden rows remain known, but unrelated mutable jobs never enter the cache.
    A failed presentation leaves its pending change unacknowledged for retry.
    """

    def __init__(self) -> None:
        self._rows: dict[str, HistoryRow] = {}
        self.visible_rows: tuple[HistoryRow, ...] = ()
        self._dirty = False

    def needs_refresh(self, row: HistoryRow) -> bool:
        return self._dirty or self._rows.get(row.job_id) != row

    def invalidate(self) -> None:
        self._dirty = True

    @property
    def pending(self) -> bool:
        return self._dirty

    def discard(self) -> None:
        """Release obsolete hidden snapshots without acknowledging a render."""
        self._rows.clear()
        self.visible_rows = ()
        self._dirty = True

    def remember(self, row: HistoryRow) -> None:
        self._rows[row.job_id] = row

    def rendered(self, rows: Iterable[HistoryRow], existing_ids: Collection[str]) -> None:
        rows = tuple(rows)
        self._rows = {key: row for key, row in self._rows.items() if key in existing_ids}
        self._rows.update((row.job_id, row) for row in rows)
        self.visible_rows = rows
        self._dirty = False
