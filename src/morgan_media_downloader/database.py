from __future__ import annotations

import json
import sqlite3
import threading
from collections.abc import Iterable
from dataclasses import dataclass
from itertools import chain, islice
from pathlib import Path
from uuid import UUID

from .archive_file import Fingerprint
from .models import DownloadJob, JobStatus
from .media_identity import verified_media_key
from .history_presentation import HistoryRow, history_row_from_record
from .paths import application_support_dir
from .scheduler_policy import interrupt_unowned_job


@dataclass(frozen=True, slots=True)
class ArchiveCandidate:
    """A claimed primary output, not proof of a present or verified file."""
    attempt_id: str
    media_identity: str
    job_id: str
    path: str
    completed_at: str


@dataclass(frozen=True, slots=True)
class ArchiveFileBaseline:
    volume_id: UUID
    fingerprint: Fingerprint


ArchiveOutputSet = tuple[tuple[str, ArchiveFileBaseline], ...]


@dataclass(frozen=True, slots=True)
class ArchiveLocation:
    candidate: ArchiveCandidate
    baseline: ArchiveFileBaseline | None
    relink: tuple[str, ArchiveFileBaseline] | None = None
    files: ArchiveOutputSet | None = None
    output_relink: ArchiveOutputSet | None = None


class Database:
    _ARCHIVE_LOCATION_COLUMNS = (
        "c.attempt_id,c.media_identity,c.job_id,c.path,c.completed_at,"
        "b.volume_id,b.device,b.inode,b.size,b.modified_ns,b.changed_ns,b.sha256,"
        "r.path,r.volume_id,r.device,r.inode,r.size,r.modified_ns,r.changed_ns,r.sha256,m.files,s.directory,s.volume_id"
    )
    _ARCHIVE_LOCATION_JOINS = (
        "LEFT JOIN archive_file_baselines_v1 b USING (attempt_id) "
        "LEFT JOIN archive_relinks_v1 r USING (attempt_id) "
        "LEFT JOIN archive_output_sets_v1 m USING (attempt_id) "
        "LEFT JOIN archive_output_relinks_v1 s USING (attempt_id)"
    )
    _UPSERT_JOB = """INSERT INTO jobs(id,status,title,source_url,output_file,created_at,updated_at,payload)
                     VALUES(?,?,?,?,?,?,?,?)
                     ON CONFLICT(id) DO UPDATE SET status=excluded.status,title=excluded.title,
                     source_url=excluded.source_url,output_file=excluded.output_file,
                     updated_at=excluded.updated_at,payload=excluded.payload"""

    def __init__(self, path: Path | None = None, *, timeout: float = 5.0):
        self.path = path or application_support_dir() / "downloads.sqlite3"
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.RLock()
        self._connection = sqlite3.connect(self.path, check_same_thread=False, timeout=timeout)
        self._connection.row_factory = sqlite3.Row
        try:
            self._migrate()
        except BaseException:
            self._connection.close()
            raise

    def _migrate(self) -> None:
        with self._lock, self._connection:
            self._connection.executescript(
                """
                PRAGMA journal_mode=WAL;
                CREATE TABLE IF NOT EXISTS jobs (
                    id TEXT PRIMARY KEY,
                    status TEXT NOT NULL,
                    title TEXT NOT NULL,
                    source_url TEXT NOT NULL,
                    output_file TEXT NOT NULL DEFAULT '',
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    payload TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_jobs_created_at ON jobs(created_at DESC);
                CREATE INDEX IF NOT EXISTS idx_jobs_status ON jobs(status);
                CREATE TABLE IF NOT EXISTS archive_candidates_v1 (
                    attempt_id TEXT PRIMARY KEY NOT NULL,
                    media_identity TEXT NOT NULL,
                    job_id TEXT NOT NULL,
                    path TEXT NOT NULL,
                    completed_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_archive_candidates_v1_media
                    ON archive_candidates_v1(media_identity);
                CREATE TABLE IF NOT EXISTS archive_file_baselines_v1 (
                    attempt_id TEXT PRIMARY KEY NOT NULL,
                    volume_id TEXT NOT NULL,
                    device INTEGER NOT NULL,
                    inode TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    modified_ns INTEGER NOT NULL,
                    changed_ns INTEGER NOT NULL,
                    sha256 TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS archive_relinks_v1 (
                    attempt_id TEXT PRIMARY KEY NOT NULL,
                    path TEXT NOT NULL,
                    volume_id TEXT NOT NULL,
                    device INTEGER NOT NULL,
                    inode TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    modified_ns INTEGER NOT NULL,
                    changed_ns INTEGER NOT NULL,
                    sha256 TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS archive_output_sets_v1 (
                    attempt_id TEXT PRIMARY KEY NOT NULL,
                    files TEXT NOT NULL CHECK(length(CAST(files AS BLOB)) <= 100000)
                );
                CREATE TABLE IF NOT EXISTS archive_output_relinks_v1 (
                    attempt_id TEXT PRIMARY KEY NOT NULL,
                    directory TEXT NOT NULL,
                    volume_id TEXT NOT NULL
                );
                """
            )

    def save_job(self, job: DownloadJob) -> None:
        self.save_jobs((job,))

    @staticmethod
    def _job_values(job: DownloadJob) -> tuple:
        return (job.id, job.status.value, job.item.title, job.item.source_url, job.output_file,
                job.created_at, job.updated_at, json.dumps(job.to_dict(), ensure_ascii=False))

    def save_jobs(self, jobs: Iterable[DownloadJob]) -> None:
        """Atomically persist one caller-bounded batch; roll back on any failure."""
        iterator = iter(jobs)
        try: first = next(iterator)
        except StopIteration: return
        with self._lock, self._connection:
            self._connection.executemany(
                self._UPSERT_JOB, map(self._job_values, chain((first,), iterator)),
            )

    @staticmethod
    def archive_candidate_eligible(job: DownloadJob) -> bool:
        output = Path(job.output_file)
        return (job.kind == "media" and job.status in {JobStatus.COMPLETED, JobStatus.COMPLETED_WARNINGS}
                and verified_media_key(job.item.media_identity) is not None
                and output.is_absolute() and ".." not in output.parts and "\0" not in job.output_file
                and output.suffix.casefold() not in {".part", ".ytdl", ".aria2"}
                and job.output_file in job.final_files)

    @staticmethod
    def archive_primary_is_only_output(job: DownloadJob) -> bool:
        """The v1 shared format can verify one output, not a collection of files."""
        return job.final_files == [job.output_file]

    def save_archive_completion(
        self, job: DownloadJob, attempt_id: UUID, *, baseline: ArchiveFileBaseline | None = None, files: ArchiveOutputSet = (),
    ) -> None:
        """Commit a scheduler-fenced completion and its archive candidate.

        The caller must validate current attempt ownership before calling and
        supply any completion-time baseline. This method does not read files.
        """
        self._save_completed_archive(job, attempt_id, baseline, files, persist_job=True)

    def record_native_archive_completion(
        self, job: DownloadJob, attempt_id: UUID, *, baseline: ArchiveFileBaseline | None = None, files: ArchiveOutputSet = (),
    ) -> None:
        """Share evidence without importing the native job or its private payload."""
        if (job.options.destination_inode is None or job.options.destination_device is None
                or job.resolved_media_identity != job.item.media_identity):
            raise ValueError("Native archive completion requires an owned destination and verified identity")
        self._save_completed_archive(job, attempt_id, baseline, files, persist_job=False)

    def _save_completed_archive(self, job, attempt_id, baseline, files, *, persist_job: bool) -> None:
        if not isinstance(attempt_id, UUID) or not self.archive_candidate_eligible(job):
            raise ValueError("Archive completion requires an attempt, identity and primary final output")
        key = str(attempt_id)
        values = (job.item.media_identity, job.id, job.output_file)
        manifest = None
        if files:
            payload = []
            for path, item in files:
                fp = item.fingerprint
                payload.append(dict(path=path, volume=str(item.volume_id), device=fp.device, inode=str(fp.inode),
                                    size=fp.size, modified_ns=fp.modified_ns, changed_ns=fp.changed_ns, sha256=fp.sha256))
            manifest = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
            decoded = self._decode_output_set(manifest, job.output_file)
            if not decoded or {path for path, _ in decoded} != set(job.final_files) or len(decoded) != len(job.final_files):
                raise ValueError("Archive manifest must cover the entire final output set")
        with self._lock, self._connection:
            inserted = self._connection.execute(
                """INSERT INTO archive_candidates_v1(attempt_id,media_identity,job_id,path,completed_at)
                   VALUES(?,?,?,?,?) ON CONFLICT(attempt_id) DO NOTHING""",
                (key, *values, job.updated_at),
            )
            if inserted.rowcount == 0:
                existing = self._connection.execute(
                    "SELECT media_identity,job_id,path FROM archive_candidates_v1 WHERE attempt_id = ?", (key,)
                ).fetchone()
                if tuple(existing) != values:
                    raise ValueError("Conflicting archive attempt")
                return  # An old terminal callback must not recreate a cleared queue row.
            if persist_job:
                self._connection.execute(self._UPSERT_JOB, self._job_values(job))
            if baseline is not None and self.archive_primary_is_only_output(job):
                self._insert_archive_baseline(ArchiveCandidate(key, *values, job.updated_at), baseline)
            if manifest is not None:
                self._connection.execute("INSERT INTO archive_output_sets_v1 VALUES (?,?)", (key, manifest))

    def archive_locations(self, media_identities: Iterable[str]) -> list[ArchiveLocation]:
        """Read stored candidates and optional baselines without probing storage."""
        keys = iter(dict.fromkeys(key for key in media_identities if key))
        result: list[ArchiveLocation] = []
        with self._lock:
            while batch := tuple(islice(keys, 400)):
                placeholders = ",".join("?" for _ in batch)
                rows = self._connection.execute(
                    f"SELECT {self._ARCHIVE_LOCATION_COLUMNS} FROM archive_candidates_v1 c {self._ARCHIVE_LOCATION_JOINS} "
                    f"WHERE c.media_identity IN ({placeholders}) "
                    "ORDER BY c.media_identity,c.completed_at,c.attempt_id", batch,
                )
                result.extend(map(self._archive_location, rows))
        return result

    def archive_admission_locations(self, media_identities: Iterable[str]) -> dict[str, tuple[list[ArchiveLocation], bool]]:
        """Mirror native admission: four newest rows plus one overflow sentinel per ID."""
        keys = iter(dict.fromkeys(key for key in media_identities if key))
        locations: dict[str, list[ArchiveLocation]] = {}
        overflow: set[str] = set()
        with self._lock:
            while batch := tuple(islice(keys, 200)):
                values = ",".join("(?)" for _ in batch)
                rows = self._connection.execute(f"""
                    WITH selected(key) AS (VALUES {values}), latest(id) AS (
                        SELECT c.rowid FROM selected s JOIN archive_candidates_v1 c ON c.rowid IN (
                            SELECT a.rowid FROM archive_candidates_v1 a
                            WHERE a.media_identity = s.key ORDER BY a.rowid DESC LIMIT 5
                        )
                    )
                    SELECT {self._ARCHIVE_LOCATION_COLUMNS}
                    FROM latest l JOIN archive_candidates_v1 c ON c.rowid = l.id {self._ARCHIVE_LOCATION_JOINS}
                    ORDER BY c.rowid DESC
                    """, batch)
                for row in rows:
                    key = row[1]
                    group = locations.setdefault(key, [])
                    if len(group) < 4:
                        group.append(self._archive_location(row))
                    else:
                        overflow.add(key)
        return {key: (group, key in overflow) for key, group in locations.items()}

    def _archive_location(self, row) -> ArchiveLocation:
        original = self._decode_archive_baseline(row[5:12])
        replacement = self._decode_archive_baseline(row[13:20])
        if row[20] is not None:
            files = self._decode_output_set(row[20], row[3])
            link = None
            if files is not None and isinstance(row[21], str) and isinstance(row[22], str):
                try:
                    folder, volume = Path(row[21]), UUID(row[22])
                    if (folder.is_absolute() and ".." not in folder.parts and str(folder) == row[21]
                            and "\0" not in row[21] and len(row[21].encode("utf-8")) <= 4096):
                        link = tuple((str(folder / Path(path).name), ArchiveFileBaseline(volume, item.fingerprint))
                                     for path, item in files)
                except ValueError:
                    pass
            return ArchiveLocation(ArchiveCandidate(*row[:5]), None, files=files, output_relink=link)
        relink = None
        if (original is not None and replacement is not None and self.valid_archive_relink_path(row[12])
                and original.fingerprint.sha256 == replacement.fingerprint.sha256
                and original.fingerprint.size == replacement.fingerprint.size):
            relink = (row[12], replacement)
        return ArchiveLocation(ArchiveCandidate(*row[:5]), original, relink)

    @classmethod
    def _decode_output_set(cls, raw, primary):
        if not isinstance(raw, str) or len(raw.encode("utf-8")) > 100_000:
            return None
        try:
            entries = json.loads(raw)
            if not isinstance(entries, list) or not 2 <= len(entries) <= 16:
                return None
            paths = set()
            results = []
            folder = Path(primary).parent
            volume = None
            total = 0
            for entry in entries:
                path = entry["path"]
                if (not cls.valid_archive_relink_path(path) or len(path.encode("utf-8")) > 4096
                        or Path(path).parent != folder or path in paths):
                    return None
                baseline = cls._decode_archive_baseline(tuple(entry[key] for key in (
                    "volume", "device", "inode", "size", "modified_ns", "changed_ns", "sha256")))
                if baseline is None or (volume is not None and baseline.volume_id != volume):
                    return None
                volume = baseline.volume_id
                total += baseline.fingerprint.size
                if total > 64 * 1024 * 1024:
                    return None
                paths.add(path)
                results.append((path, baseline))
            return tuple(results) if primary in paths else None
        except (ValueError, KeyError, TypeError, RecursionError):
            return None

    @staticmethod
    def valid_archive_relink_path(path: str | None) -> bool:
        return (isinstance(path, str) and "\0" not in path and Path(path).is_absolute()
                and ".." not in Path(path).parts
                and Path(path).suffix.casefold() not in {".part", ".ytdl", ".aria2"})

    def save_archive_relink(self, candidate: ArchiveCandidate, path: str, baseline: ArchiveFileBaseline) -> bool:
        """Record a caller-verified replacement without modifying the original completion."""
        fp = baseline.fingerprint
        values = (str(baseline.volume_id), fp.device, str(fp.inode), fp.size,
                  fp.modified_ns, fp.changed_ns, fp.sha256)
        if (not self.valid_archive_relink_path(path) or not isinstance(baseline.volume_id, UUID)
                or self._decode_archive_baseline(values) is None):
            return False
        with self._lock, self._connection:
            inserted = self._connection.execute(
                """INSERT INTO archive_relinks_v1
                       (attempt_id,path,volume_id,device,inode,size,modified_ns,changed_ns,sha256)
                   SELECT c.attempt_id,?,?,?,?,?,?,?,?
                   FROM archive_candidates_v1 c JOIN archive_file_baselines_v1 b USING (attempt_id)
                   WHERE c.attempt_id=? AND c.media_identity=? AND c.job_id=? AND c.path=? AND c.completed_at=?
                     AND b.size=? AND b.sha256=?
                   ON CONFLICT(attempt_id) DO UPDATE SET path=excluded.path,volume_id=excluded.volume_id,
                       device=excluded.device,inode=excluded.inode,size=excluded.size,
                       modified_ns=excluded.modified_ns,changed_ns=excluded.changed_ns,sha256=excluded.sha256""",
                (path, *values, candidate.attempt_id, candidate.media_identity, candidate.job_id,
                 candidate.path, candidate.completed_at, fp.size, fp.sha256),
            )
        return inserted.rowcount == 1

    def archive_candidates(self, media_identities: Iterable[str]) -> list[ArchiveCandidate]:
        return [location.candidate for location in self.archive_locations(media_identities)]

    def save_archive_baseline(self, candidate: ArchiveCandidate, baseline: ArchiveFileBaseline) -> bool:
        """Attach the first validated result of a completion-time file probe.

        The caller owns the probe and verifies volume/bytes, not this DB.
        Never replace a baseline with later bytes found at the same path.
        """
        with self._lock, self._connection:
            return self._insert_archive_baseline(candidate, baseline)

    def _insert_archive_baseline(self, candidate: ArchiveCandidate, baseline: ArchiveFileBaseline) -> bool:
        fingerprint = baseline.fingerprint
        if (not isinstance(baseline.volume_id, UUID) or fingerprint.size <= 0
                or len(fingerprint.sha256) != 64 or any(c not in "0123456789abcdef" for c in fingerprint.sha256)):
            raise ValueError("Invalid archive file baseline")
        inserted = self._connection.execute(
                """INSERT INTO archive_file_baselines_v1
                       (attempt_id,volume_id,device,inode,size,modified_ns,changed_ns,sha256)
                   SELECT attempt_id,?,?,?,?,?,?,? FROM archive_candidates_v1
                   WHERE attempt_id=? AND media_identity=? AND job_id=? AND path=? AND completed_at=?
                     AND NOT EXISTS (SELECT 1 FROM archive_output_sets_v1 m WHERE m.attempt_id=archive_candidates_v1.attempt_id)
                   ON CONFLICT(attempt_id) DO NOTHING""",
                (str(baseline.volume_id), fingerprint.device, str(fingerprint.inode), fingerprint.size,
                 fingerprint.modified_ns, fingerprint.changed_ns, fingerprint.sha256,
                 candidate.attempt_id, candidate.media_identity, candidate.job_id, candidate.path, candidate.completed_at),
        )
        return inserted.rowcount == 1

    def archive_baseline(self, candidate: ArchiveCandidate) -> ArchiveFileBaseline | None:
        with self._lock:
            row = self._connection.execute(
                """SELECT b.volume_id,b.device,b.inode,b.size,b.modified_ns,b.changed_ns,b.sha256
                   FROM archive_file_baselines_v1 b JOIN archive_candidates_v1 c USING (attempt_id)
                   WHERE c.attempt_id=? AND c.media_identity=? AND c.job_id=? AND c.path=? AND c.completed_at=?""",
                (candidate.attempt_id, candidate.media_identity, candidate.job_id, candidate.path, candidate.completed_at),
            ).fetchone()
        return self._decode_archive_baseline(row)

    @staticmethod
    def _decode_archive_baseline(row) -> ArchiveFileBaseline | None:
        if row is None or row[0] is None:
            return None
        try:
            baseline = ArchiveFileBaseline(UUID(row[0]), Fingerprint(row[1], int(row[2]), *row[3:]))
            fingerprint = baseline.fingerprint
            if (not all(type(value) is int for value in (
                    fingerprint.device, fingerprint.inode, fingerprint.size,
                    fingerprint.modified_ns, fingerprint.changed_ns))
                    or fingerprint.size <= 0 or len(fingerprint.sha256) != 64
                    or any(c not in "0123456789abcdef" for c in fingerprint.sha256)):
                return None
            return baseline
        except (ValueError, TypeError, AttributeError):
            return None

    def load_jobs(self) -> list[DownloadJob]:
        with self._lock:
            rows = self._connection.execute("SELECT payload FROM jobs ORDER BY created_at ASC").fetchall()
        jobs = []
        for row in rows:
            try:
                job = DownloadJob.from_dict(json.loads(row["payload"]))
                interrupt_unowned_job(job)
                jobs.append(job)
            except (ValueError, TypeError, KeyError, json.JSONDecodeError):
                continue
        return jobs

    def clear_completed(self) -> None:
        with self._lock, self._connection:
            self._connection.execute("DELETE FROM jobs WHERE status IN (?, ?)",
                                     (JobStatus.COMPLETED.value, JobStatus.COMPLETED_WARNINGS.value))

    def remove_job(self, job_id: str) -> None:
        self.remove_jobs((job_id,))

    def remove_jobs(self, job_ids: Iterable[str]) -> None:
        """Atomically remove queue records only; never touches downloaded files."""
        iterator = iter(job_ids)
        try: first = next(iterator)
        except StopIteration: return
        with self._lock, self._connection:
            self._connection.executemany("DELETE FROM jobs WHERE id = ?", ((job_id,) for job_id in chain((first,), iterator)))

    def search_history(self, query: str = "", status: str = "All") -> list[DownloadJob]:
        return [DownloadJob.from_dict(json.loads(row["payload"]))
                for row in self._history_records(query, status)]

    def search_history_rows(self, query: str = "", status: str = "All") -> list[HistoryRow]:
        """Fresh immutable display records; no live-job cache or schema changes."""
        return [history_row_from_record(json.loads(row["payload"]))
                for row in self._history_records(query, status)]

    def _history_records(self, query: str, status: str) -> list[sqlite3.Row]:
        clauses, values = [], []
        if query:
            clauses.append("(title LIKE ? OR source_url LIKE ? OR output_file LIKE ?)")
            needle = f"%{query}%"
            values.extend([needle, needle, needle])
        if status != "All":
            clauses.append("status = ?")
            values.append(status)
        where = " WHERE " + " AND ".join(clauses) if clauses else ""
        with self._lock:
            return self._connection.execute(
                "SELECT payload FROM jobs" + where + " ORDER BY created_at DESC", values
            ).fetchall()

    def close(self) -> None:
        with self._lock:
            self._connection.close()
