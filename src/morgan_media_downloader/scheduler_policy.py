"""Pure queue dispatch policy shared independently of UI and worker ownership."""
from collections.abc import Iterable, Mapping
from dataclasses import dataclass
import time

from .models import DownloadJob, JobStatus

OWNED_JOB_STATES = frozenset({
    JobStatus.ANALYSING, JobStatus.DOWNLOADING, JobStatus.CONVERTING,
    JobStatus.FETCHING_METADATA, JobStatus.SEEDING,
})


def interrupt_unowned_job(job: DownloadJob) -> bool:
    """Project a previously running job after its owner is known to be gone."""
    if job.status not in OWNED_JOB_STATES:
        return False
    job.status = JobStatus.INTERRUPTED
    job.active_extractor_task = job.active_transfer_task = job.active_postprocess_task = False
    return True


def reconcile_stuck_job(job: DownloadJob, *, now: float | None = None, timeout: float = 15.0) -> bool:
    """Fail a zero-byte zombie state while leaving genuine work alone."""
    if job.status != JobStatus.DOWNLOADING: return False
    if job.metadata_success or job.formats_playable or job.downloaded_bytes: return False
    if job.active_extractor_task:
        job.status = JobStatus.ANALYSING; job.postprocessing_stage = "Resolving media"; return True
    if job.active_transfer_task or job.active_postprocess_task: return False
    current = now if now is not None else time.time()
    since = job.last_progress_timestamp or job.last_state_transition or 0.0
    if since and current - since < timeout: return False
    job.status = JobStatus.FAILED; job.failure_stage = "Format resolution"
    job.failure_code = "Extractor returned no media"
    job.error = "No playable media was found and no extractor or transfer task remained active."
    job.postprocessing_stage = "Failed — Extractor returned no media"
    job.active_extractor_task = job.active_transfer_task = job.active_postprocess_task = False
    return True


@dataclass
class DispatchCapacity:
    media: int
    torrents: int

    @classmethod
    def from_queue(
        cls, jobs: Mapping[str, DownloadJob], active_ids: Iterable[str],
        media_limit: int, torrent_limit: int,
    ) -> "DispatchCapacity":
        media = torrents = 0
        for job_id in active_ids:
            job = jobs.get(job_id)
            if job is None:
                continue
            if job.kind == "media":
                media += 1
            elif job.kind == "torrent":
                torrents += 1
        return cls(max(0, media_limit - media), max(0, torrent_limit - torrents))

    def waiting(self, jobs: Iterable[DownloadJob]) -> Iterable[DownloadJob]:
        """Yield eligible jobs in order; caller consumes a slot on admission.

        Route rejection must not consume a slot or block a different job.
        This policy does not persist, start work, or claim queue ownership.
        """
        if not self.media and not self.torrents:
            return
        waiting = tuple(job for job in jobs if job.status == JobStatus.WAITING)
        for job in waiting:
            if not self.media and not self.torrents:
                break
            if job.status == JobStatus.WAITING and (self.torrents if job.kind == "torrent" else self.media):
                yield job

    def consume(self, kind: str) -> None:
        if kind == "torrent":
            self.torrents -= 1
        else:
            self.media -= 1
