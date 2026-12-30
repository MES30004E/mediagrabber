"""Test-only engine boundary for reviewed native transfer integration."""
import os
from pathlib import Path
import signal
import time

from morgan_media_downloader.backend import service
from morgan_media_downloader.backend.worker import main
from morgan_media_downloader.models import JobStatus, MediaItem
from morgan_media_downloader.yt_runtime import RuntimeSnapshot


def analyse(value, *_args, **_kwargs):
    assert value == "https://example.test/reviewed-fixture"
    if os.environ.get("MEDIAGRABBER_FIXTURE_ROUTE"):
        assert _args[0] == os.environ["MEDIAGRABBER_FIXTURE_ROUTE"]
    if os.environ.get("MEDIAGRABBER_FIXTURE_BROWSER"):
        assert _args[3:7] == ("Browser Cookies", os.environ["MEDIAGRABBER_FIXTURE_BROWSER"], "", "")
    if (size := os.environ.get("MEDIAGRABBER_FIXTURE_BATCH_SIZE", "")).isdigit():
        return [MediaItem(value, "Reviewed fixture", media_identity=f"v1:youtube:{index:011d}")
                for index in range(int(size))], "None"
    if os.environ.get("MEDIAGRABBER_FIXTURE_BATCH") == "distinct":
        return [MediaItem(value, "Reviewed fixture", media_identity=f"v1:youtube:{key}")
                for key in ("AbCdEF123_-", "BBCDEFGHIJK", "CBCDEFGHIJK")], "None"
    if os.environ.get("MEDIAGRABBER_FIXTURE_BATCH") == "1":
        return [MediaItem(value, "Reviewed fixture", media_identity=f"v1:youtube:{key}")
                for key in ("AbCdEF123_-", "AbCdEF123_-", "BBCDEFGHIJK")], "None"
    if os.environ.get("MEDIAGRABBER_FIXTURE_WITHOUT_IDENTITY") == "1":
        return [MediaItem(value, "Reviewed fixture")], "None"
    return [MediaItem(value, "Reviewed fixture", media_identity="v1:youtube:AbCdEF123_-")], "None"


def download(job, _proxy, _provider, _home, progress, stop, _runtime, _diagnostic):
    assert not stop.is_set()
    assert job.item.title == "Reviewed fixture"
    assert job.options.protect_distinct_output
    if os.environ.get("MEDIAGRABBER_FIXTURE_ROUTE"):
        assert _proxy == os.environ["MEDIAGRABBER_FIXTURE_ROUTE"]
    if os.environ.get("MEDIAGRABBER_FIXTURE_BROWSER"):
        assert job.options.authentication_mode == "Browser Cookies"
        assert job.options.cookies_browser == os.environ["MEDIAGRABBER_FIXTURE_BROWSER"]
        assert not job.options.cookies_file
    if os.environ.get("MEDIAGRABBER_FIXTURE_FORMAT") == "mkv720":
        if job.item.media_identity == "v1:youtube:BBCDEFGHIJK":
            assert (job.options.audio_format, job.options.quality, job.options.write_subtitles) == ("MP3", "Best", False)
            assert job.options.audio_format_id == "fixture-audio"
            assert not job.options.audio_language
        else:
            assert not job.options.audio_language
            assert not job.options.audio_format_id
            assert (job.options.quality, job.options.container, job.options.compatibility) == (
                "720p", "MKV", "Original / Best Available")
            assert (job.options.subtitle_source, job.options.subtitle_language, job.options.write_subtitles,
                    job.options.embed_subtitles) == ("Automatic captions only", "zh-Hant", True, False)
    if job.options.destination_inode is not None:
        info = Path(job.options.download_dir).stat()
        assert (info.st_dev, info.st_ino) == (job.options.destination_device, job.options.destination_inode)
    job.status = JobStatus.DOWNLOADING
    job.total_bytes = 20
    job.progress = 50
    if marker := os.environ.get("MEDIAGRABBER_FIXTURE_STUBBORN_PID"):
        Path(marker).write_text(str(os.getpid()), encoding="ascii")
        progress(job)
        time.sleep(15)
        raise RuntimeError("Fixture worker outlived its abort deadline")
    if os.environ.get("MEDIAGRABBER_FIXTURE_INTERRUPT") == "1":
        partial = Path(job.options.download_dir) / "reviewed-fixture.mp4.part"
        with partial.open("xb") as handle:
            handle.write(b"synthetic partial")
        progress(job)
        if not stop.wait(15):
            raise RuntimeError("Cancellation fixture did not receive a stop request")
        return job
    if os.environ.get("MEDIAGRABBER_FIXTURE_SLOW_PROGRESS") == "1":
        for count in range(1, 9):
            job.downloaded_bytes = count
            progress(job)
            if stop.wait(0.65):
                return job
    progress(job)
    failure = os.environ.get("MEDIAGRABBER_FIXTURE_BATCH_FAILURE")
    if failure in {"1", "auth"} and job.item.media_identity == "v1:youtube:AbCdEF123_-":
        job.status = JobStatus.FAILED
        if failure == "auth":
            job.error = "Sign in required: private fixture text"
        return job
    path = Path(job.options.download_dir) / "reviewed-fixture.mp4"
    with path.open("xb") as handle:
        handle.write(b"synthetic transfer")
    job.output_file = str(path)
    job.final_files = [str(path)]
    job.resolved_media_identity = job.item.media_identity
    job.status = JobStatus.COMPLETED
    return job


service.bundled_runtime = lambda: RuntimeSnapshot("fixture", "Fixture", object)
service.analyse_with_authentication = analyse
service.download_job = download
# This worker replaces the engine, including conversion, with synthetic output.
# Keep its advertised capability independent of the runner's installed tools.
service.find_binary = lambda name: f"/fixture/bin/{name}" if name in {"ffmpeg", "ffprobe"} else None
if os.environ.get("MEDIAGRABBER_FIXTURE_STUBBORN_PID"):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
raise SystemExit(main())
