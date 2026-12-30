import threading
from pathlib import Path
from uuid import uuid4

import pytest

from morgan_media_downloader.downloader import download_job
from morgan_media_downloader.models import DownloadJob, DownloadOptions, JobStatus, MediaItem


FORMATS = [
    {"format_id": "v", "url": "u", "height": 720, "tbr": 100, "ext": "mp4", "vcodec": "avc1", "acodec": "none"},
    {"format_id": "a", "url": "u", "abr": 100, "ext": "m4a", "vcodec": "none", "acodec": "aac"},
]


class FakeYDL:
    attempts = []
    fail_cookie_format = False
    require_login = False
    private_failure = False

    def __init__(self, options):
        self.params = options
        self.__class__.attempts.append(options.copy())
    def __enter__(self): return self
    def __exit__(self, *_args): return None
    def extract_info(self, _url, download=False):
        if self.require_login and "cookiesfrombrowser" not in self.params:
            raise RuntimeError("Sign in required")
        return {"title": "Readable title", "ext": "mp4", "formats": FORMATS}
    def process_ie_result(self, info, download=True):
        if self.private_failure:
            raise RuntimeError("Private video: Requested format is not available")
        if self.fail_cookie_format and "cookiesfrombrowser" in self.params:
            raise RuntimeError("Requested format is not available")
        output = Path(self.params["outtmpl"].replace("%(title)s", info["title"]).replace("%(ext)s", "mp4"))
        output.parent.mkdir(parents=True, exist_ok=True); output.write_bytes(b"media")
        for hook in self.params.get("post_hooks", []): hook(str(output))
        return {**info, "filepath": str(output)}
    def prepare_filename(self, info):
        return self.params["outtmpl"].replace("%(title)s", info["title"]).replace("%(ext)s", "mp4")


def _run(tmp_path, monkeypatch, mode="Auto", profile=""):
    FakeYDL.attempts = []; FakeYDL.fail_cookie_format = False; FakeYDL.require_login = False; FakeYDL.private_failure = False
    monkeypatch.setattr("morgan_media_downloader.downloader._ydl_class", lambda *_: FakeYDL)
    options = DownloadOptions(download_dir=str(tmp_path), authentication_mode=mode,
                              cookies_browser="Chrome", browser_profile=profile,
                              verify_postprocessing=False)
    job = DownloadJob(MediaItem("https://youtube.test/video", "Readable title"), options)
    return job, lambda: download_job(job, None, "provider", "", lambda _job: None, threading.Event())


def test_auto_download_starts_without_cookies_and_uses_readable_title(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch)
    result = run()
    assert "cookiesfrombrowser" not in FakeYDL.attempts[0]
    assert result.effective_authentication == "Auto -> None"
    assert Path(result.output_file).name == "Readable title.mp4"
    assert result.final_files == [str((tmp_path / "Readable title.mp4").resolve())]


@pytest.mark.parametrize("returned", ["AbCdEF123_-", "abcdefghijk", None])
def test_fallback_archive_identity_requires_transfer_result_agreement(tmp_path, monkeypatch, returned):
    job, run = _run(tmp_path, monkeypatch)
    job.item.media_identity = "v1:youtube:AbCdEF123_-"
    job.resolved_media_identity = "v1:youtube:abcdefghijk"  # A prior attempt is not evidence.
    extract, transfer = FakeYDL.extract_info, FakeYDL.process_ie_result

    def resolved(self, url, download=False):
        return dict(extract(self, url, download=download), extractor_key="Youtube", id="AbCdEF123_-")

    def completed(self, info, download=True):
        result = transfer(self, info, download=download)
        result["id"] = returned
        return result

    monkeypatch.setattr(FakeYDL, "extract_info", resolved)
    monkeypatch.setattr(FakeYDL, "process_ie_result", completed)
    result = run()
    assert result.status in {JobStatus.COMPLETED, JobStatus.COMPLETED_WARNINGS}
    assert result.resolved_media_identity == ("v1:youtube:AbCdEF123_-" if returned == "AbCdEF123_-" else "")


@pytest.mark.parametrize("occupied", [False, True])
def test_archive_retry_never_adopts_existing_destination(tmp_path, monkeypatch, occupied):
    target = tmp_path / f"MediaGrabber-{uuid4()}"
    job, run = _run(target, monkeypatch)
    job.fresh_archive_destination = True
    job.created_job_directory = str(target)
    if occupied:
        target.mkdir()
        (target / "sentinel").write_bytes(b"untouched")
    result = run()
    if occupied:
        assert result.status == JobStatus.FAILED
        assert not FakeYDL.attempts
        assert list(target.iterdir()) == [target / "sentinel"]
        assert (target / "sentinel").read_bytes() == b"untouched"
    else:
        assert result.status in {JobStatus.COMPLETED, JobStatus.COMPLETED_WARNINGS}
        assert result.options.destination_inode == target.stat().st_ino
        assert Path(result.output_file).parent == target.resolve()


def test_reserved_destination_is_not_recreated_after_it_disappears(tmp_path, monkeypatch):
    folder = tmp_path / "reserved"
    folder.mkdir()
    job, run = _run(folder, monkeypatch)
    info = folder.stat()
    job.options.destination_device, job.options.destination_inode = info.st_dev, info.st_ino
    folder.rename(tmp_path / "relocated")
    with pytest.raises(FileNotFoundError):
        run()
    assert not folder.exists()
    assert not FakeYDL.attempts


def test_reserved_destination_rejects_replacement_before_starting_engine(tmp_path, monkeypatch):
    folder = tmp_path / "reserved"
    folder.mkdir()
    job, run = _run(folder, monkeypatch)
    info = folder.stat()
    job.options.destination_device, job.options.destination_inode = info.st_dev, info.st_ino
    folder.rename(tmp_path / "relocated")
    folder.mkdir()
    with pytest.raises(ValueError, match="destination changed"):
        run()
    assert not list(folder.iterdir())
    assert not FakeYDL.attempts


def test_reserved_destination_rechecks_after_metadata_and_before_transfer(tmp_path, monkeypatch):
    folder = tmp_path / "reserved"
    folder.mkdir()
    job, run = _run(folder, monkeypatch)
    identity = folder.stat()
    job.options.destination_device, job.options.destination_inode = identity.st_dev, identity.st_ino
    extract = FakeYDL.extract_info

    def replace_during_analysis(self, url, download=False):
        result = extract(self, url, download=download)
        folder.rename(tmp_path / "relocated")
        folder.mkdir()
        return result

    def forbidden(*args, **kwargs):
        pytest.fail("Transfer must not start against replacement storage")

    monkeypatch.setattr(FakeYDL, "extract_info", replace_during_analysis)
    monkeypatch.setattr(FakeYDL, "process_ie_result", forbidden)
    result = run()
    assert result.status == JobStatus.FAILED
    assert not list(folder.iterdir())
    assert not result.final_files


def test_reserved_destination_swap_at_completion_does_not_claim_replacement_file(tmp_path, monkeypatch):
    folder = tmp_path / "reserved"
    folder.mkdir()
    job, run = _run(folder, monkeypatch)
    identity = folder.stat()
    job.options.destination_device, job.options.destination_inode = identity.st_dev, identity.st_ino

    def swap_then_notify(self, info, download=True):
        folder.rename(tmp_path / "relocated")
        folder.mkdir()
        replacement = folder / "Readable title.mp4"
        replacement.write_bytes(b"unowned fixture")
        self.params["post_hooks"][0](str(replacement))

    monkeypatch.setattr(FakeYDL, "process_ie_result", swap_then_notify)
    result = run()
    assert result.status == JobStatus.FAILED
    assert not result.final_files
    assert (folder / "Readable title.mp4").read_bytes() == b"unowned fixture"


def test_reserved_destination_rechecks_after_http_403_metadata_refresh(tmp_path, monkeypatch):
    folder = tmp_path / "reserved"
    folder.mkdir()
    job, run = _run(folder, monkeypatch)
    identity = folder.stat()
    job.options.destination_device, job.options.destination_inode = identity.st_dev, identity.st_ino
    extract = FakeYDL.extract_info
    transfers = 0

    def fail_first_transfer(self, info, download=True):
        nonlocal transfers
        transfers += 1
        if transfers == 1:
            raise RuntimeError("HTTP Error 403")
        pytest.fail("The worker retried against a replacement directory")

    def refresh(self, url, download=False):
        info = extract(self, url, download=download)
        if transfers == 1:
            folder.rename(tmp_path / "relocated")
            folder.mkdir()
        return info

    monkeypatch.setattr(FakeYDL, "process_ie_result", fail_first_transfer)
    monkeypatch.setattr(FakeYDL, "extract_info", refresh)
    result = run()
    assert transfers == 1
    assert result.status == JobStatus.FAILED
    assert not list(folder.iterdir())


def test_reserved_destination_swap_during_verification_prevents_success(tmp_path, monkeypatch):
    folder = tmp_path / "reserved"
    folder.mkdir()
    job, run = _run(folder, monkeypatch)
    identity = folder.stat()
    job.options.destination_device, job.options.destination_inode = identity.st_dev, identity.st_ino
    job.options.compatibility = "Original / Best Available"
    job.options.verify_postprocessing = True

    def verify(*args, **kwargs):
        folder.rename(tmp_path / "relocated")
        folder.mkdir()
        return {"video": True}, []

    monkeypatch.setattr("morgan_media_downloader.downloader.verify_requested_postprocessing", verify)
    result = run()
    assert result.status == JobStatus.FAILED
    assert not list(folder.iterdir())
    assert (tmp_path / "relocated" / "Readable title.mp4").read_bytes() == b"media"


@pytest.mark.parametrize("reviewed,extractor,changed", [
    ("v1:youtube:AbCdEF123_-", "Youtube", "abCdEF123_-"),
    ("v1:vimeo:123456789", "Vimeo", "123456788"),
    ("v1:dailymotion:kAb1Cd2Ef3", "Dailymotion", "kab1Cd2Ef3"),
    ("v1:dailymotion:xabc123", "DailymotionPlaylist", "xabc123"),
])
def test_native_reviewed_platform_id_must_match_full_extraction(tmp_path, monkeypatch, reviewed, extractor, changed):
    job, run = _run(tmp_path, monkeypatch)
    job.item.media_identity = reviewed
    info = tmp_path.stat()
    job.options.destination_device, job.options.destination_inode = info.st_dev, info.st_ino
    extract = FakeYDL.extract_info

    def changed_identity(self, url, download=False):
        return dict(extract(self, url, download=download), extractor_key=extractor, id=changed)

    def forbidden(*args, **kwargs):
        pytest.fail("A different full-extraction identity must not be downloaded")

    monkeypatch.setattr(FakeYDL, "extract_info", changed_identity)
    monkeypatch.setattr(FakeYDL, "process_ie_result", forbidden)
    result = run()
    assert result.status == JobStatus.FAILED
    assert not result.final_files


def test_auto_login_failure_retries_with_real_chrome_profile(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch, profile="Profile 2")
    FakeYDL.require_login = True
    result = run()
    assert len(FakeYDL.attempts) == 2
    assert FakeYDL.attempts[1]["cookiesfrombrowser"] == ("chrome", "Profile 2", None, None)
    assert result.effective_authentication == "Auto -> Browser Cookies"


def test_explicit_cookie_format_failure_never_drops_authentication(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch, mode="Browser Cookies")
    FakeYDL.fail_cookie_format = True
    result = run()
    assert len(FakeYDL.attempts) == 1
    assert "cookiesfrombrowser" in FakeYDL.attempts[0]
    assert result.effective_authentication == "Browser Cookies"
    assert result.status == JobStatus.FAILED


def test_quality_fallback_becomes_completed_with_warning(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch)
    job.options.quality = "1080p"
    result = run()
    assert result.status == JobStatus.COMPLETED_WARNINGS
    assert "1080p unavailable. Using 720p." in result.warnings


def test_private_authenticated_failure_does_not_retry_without_cookies(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch, mode="Browser Cookies")
    FakeYDL.private_failure = True
    result = run()
    assert len(FakeYDL.attempts) == 1
    assert result.status == JobStatus.FAILED


def test_companion_download_consumes_only_memory_snapshot(tmp_path, monkeypatch):
    from test_companion import sample
    from morgan_media_downloader.youtube_companion.storage import KeychainSessionStore
    from yt_dlp.cookies import YoutubeDLCookieJar
    import io
    loads = []
    def load(_):
        loads.append(True)
        assert len(loads) == 1, "Download attempt must not reread secure storage"
        return {"cookies": [sample()]}
    monkeypatch.setattr(KeychainSessionStore, "load", load)
    job, run = _run(tmp_path, monkeypatch, mode="YouTube Companion")
    extract = FakeYDL.extract_info
    def authenticated_extract(self, *args, **kw):
        source = self.params["cookiefile"]
        assert isinstance(source, io.StringIO) and "cookiesfrombrowser" not in self.params
        jar = YoutubeDLCookieJar(source); jar.load()
        assert [(cookie.name, cookie.value) for cookie in jar] == [("SID", "synthetic-session")]
        return extract(self, *args, **kw)
    monkeypatch.setattr(FakeYDL, "extract_info", authenticated_extract)
    result = run()
    assert result.status in {JobStatus.COMPLETED, JobStatus.COMPLETED_WARNINGS}
    assert result.effective_authentication == "YouTube Companion" and len(loads) == 1
    assert "synthetic-session" not in str(result.to_dict())


def test_player_failure_does_not_reuse_playlist_or_previous_attempt_success(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch, mode="Browser Cookies")
    job.metadata_success = True; job.formats_playable = 828; job.formats_total = 828
    def fail(*_args, **_kwargs): raise RuntimeError("[youtube] synthetic: The page needs to be reloaded.")
    monkeypatch.setattr(FakeYDL, "extract_info", fail)
    result = run()
    assert result.status == JobStatus.FAILED and result.failure_stage == "Analysis"
    assert result.failure_code == "YouTube player extraction"
    assert not result.metadata_success and result.formats_playable == 0 and result.formats_total == 0
    assert len(FakeYDL.attempts) == 1 and "cookiesfrombrowser" in FakeYDL.attempts[0]


def test_transfer_refresh_player_failure_reports_refresh_stage_and_retains_auth(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch, mode="Browser Cookies")
    extracts = []; transfers = []
    original = FakeYDL.extract_info
    def extract(self, *args, **kwargs):
        extracts.append(True)
        assert "cookiesfrombrowser" in self.params
        if len(extracts) > 1: raise RuntimeError("The page needs to be reloaded.")
        return original(self, *args, **kwargs)
    def transfer(self, *_args, **_kwargs):
        transfers.append(True); raise RuntimeError("HTTP Error 403")
    monkeypatch.setattr(FakeYDL, "extract_info", extract)
    monkeypatch.setattr(FakeYDL, "process_ie_result", transfer)
    result = run()
    assert len(extracts) == 2 and len(transfers) == 1 and result.retry_count == 1
    assert result.failure_stage == "Metadata refresh" and not result.metadata_success
    assert result.failure_code == "YouTube player extraction" and result.formats_playable == 0


def test_required_audio_language_never_retries_with_a_different_track(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch, mode="Browser Cookies")
    job.options.audio_language = 'pt-BR'
    job.options.compatibility = 'Original / Best Available'
    transfers = []
    other = {**FORMATS[1], 'format_id': 'english', 'language': 'en', 'abr': 320}
    required = {**FORMATS[1], 'format_id': 'portuguese', 'language': 'pt-BR'}

    def extract(self, _url, download=False):
        assert 'cookiesfrombrowser' in self.params
        return {'title': 'Readable title', 'ext': 'mp4',
                'formats': [FORMATS[0], other] + ([] if transfers else [required])}

    def transfer(self, *_args, **_kwargs):
        transfers.append(self.params['format'])
        raise RuntimeError('HTTP Error 403')

    monkeypatch.setattr(FakeYDL, 'extract_info', extract)
    monkeypatch.setattr(FakeYDL, 'process_ie_result', transfer)
    result = run()
    assert transfers == ['best*[format_id="v"]+best*[format_id="portuguese"]']
    assert result.status == JobStatus.FAILED and result.retry_count == 1
    assert result.failure_code == 'Required audio language unavailable'
    assert not list(tmp_path.iterdir())


def test_exact_stream_is_not_substituted_after_metadata_refresh(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch, mode='Browser Cookies')
    job.options.video_format_id = 'v'
    job.options.audio_format_id = 'a'
    calls = []

    def extract(self, _url, download=False):
        assert 'cookiesfrombrowser' in self.params
        formats = FORMATS if not calls else [FORMATS[0], {**FORMATS[1], 'format_id': 'replacement'}]
        return {'title': 'Readable title', 'ext': 'mp4', 'formats': formats}

    def transfer(self, *_args, **_kwargs):
        calls.append(self.params['format'])
        raise RuntimeError('HTTP Error 403')

    monkeypatch.setattr(FakeYDL, 'extract_info', extract)
    monkeypatch.setattr(FakeYDL, 'process_ie_result', transfer)
    result = run()
    assert calls == ['best*[format_id="v"]+best*[format_id="a"]']
    assert result.status == JobStatus.FAILED and result.retry_count == 1
    assert result.failure_code == 'Selected stream unavailable'
    assert not list(tmp_path.iterdir())


def test_exact_id_is_ambiguous_even_when_duplicate_cannot_be_played(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch)
    job.options.video_format_id = 'v'

    def extract(self, _url, download=False):
        return {'title': 'Readable title', 'ext': 'mp4',
                'formats': [*FORMATS, {**FORMATS[0], 'ext': 'jpg', 'format_note': 'storyboard'}]}

    def transfer(*_args, **_kwargs):
        pytest.fail('No transfer may start for the ambiguous format ID')

    monkeypatch.setattr(FakeYDL, 'extract_info', extract)
    monkeypatch.setattr(FakeYDL, 'process_ie_result', transfer)
    result = run()
    assert result.status == JobStatus.FAILED
    assert result.failure_code == 'Selected stream unavailable'


def test_unpairable_exact_audio_fails_without_changing_authentication(tmp_path, monkeypatch):
    job, run = _run(tmp_path, monkeypatch, mode='Browser Cookies')
    job.options.audio_format_id = 'a'
    combined = {**FORMATS[0], 'format_id': 'combined', 'acodec': 'aac'}
    monkeypatch.setattr(FakeYDL, 'extract_info', lambda *_args, **_kwargs: {
        'title': 'Readable title', 'ext': 'mp4', 'formats': [combined, FORMATS[1]]})
    monkeypatch.setattr(FakeYDL, 'process_ie_result', lambda *_args, **_kwargs: pytest.fail('No transfer may start'))
    result = run()
    assert result.status == JobStatus.FAILED
    assert result.failure_code == 'Selected stream unavailable'
    assert all('cookiesfrombrowser' in attempt for attempt in FakeYDL.attempts)
