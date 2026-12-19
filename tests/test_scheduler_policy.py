from morgan_media_downloader.models import DownloadJob, DownloadOptions, JobStatus, MediaItem
from morgan_media_downloader.scheduler_policy import DispatchCapacity, interrupt_unowned_job


def job(kind, status=JobStatus.WAITING):
    return DownloadJob(MediaItem("https://example.test/item", "Fixture"), DownloadOptions(), kind=kind, status=status)


def test_full_capacity_does_not_iterate_waiting_jobs():
    running = job("media", JobStatus.DOWNLOADING)
    capacity = DispatchCapacity.from_queue({running.id: running}, [running.id, "stale"], 1, 0)

    class NoWaitingScan:
        def __iter__(self):
            raise AssertionError("A full scheduler should not read the waiting queue")

    assert list(capacity.waiting(NoWaitingScan())) == []


def test_slots_are_independent_and_rejected_routes_do_not_consume_capacity():
    rejected, admitted, spare, torrent = job("media"), job("media"), job("media"), job("torrent")
    entries = [rejected, admitted, spare, torrent]
    capacity = DispatchCapacity.from_queue({}, (), 1, 1)
    waiting = iter(capacity.waiting(entries))
    assert next(waiting) is rejected
    assert next(waiting) is admitted
    capacity.consume(admitted.kind)
    assert next(waiting) is torrent
    entries.append(job("torrent"))
    assert list(waiting) == []
    capacity.consume(torrent.kind)
    assert not capacity.media and not capacity.torrents


def test_interrupted_projection_does_not_rewrite_queued_or_terminal_jobs():
    for status in (JobStatus.WAITING, JobStatus.FAILED, JobStatus.PAUSED, JobStatus.COMPLETED):
        entry = job("media", status)
        before = entry.to_dict()
        assert not interrupt_unowned_job(entry)
        assert entry.to_dict() == before
