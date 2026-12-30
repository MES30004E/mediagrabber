import json
import threading
from pathlib import Path
from uuid import uuid4

import pytest

from morgan_media_downloader.archive_batch import check_archive_batch
from morgan_media_downloader.archive_file import capture_completion_baseline, capture_output_set
from morgan_media_downloader.archive_policy import Admission, BatchEntry
from morgan_media_downloader.backend.adapters import inspection_payload
from morgan_media_downloader.backend.service import BackendService, Operation
from morgan_media_downloader.database import Database
from morgan_media_downloader.models import DownloadJob, DownloadOptions, JobStatus, MediaItem
from morgan_media_downloader.backend.protocol import Configuration, parse_command
from morgan_media_downloader.yt_runtime import RuntimeSnapshot
from test_backend_protocol import command


class FixtureYDL:
    calls = []
    entered = None
    release = None
    private = False

    def __init__(self, params): self.params = params
    def __enter__(self): return self
    def __exit__(self, *_): pass
    def extract_info(self, target, download=False):
        self.calls.append((target, self.params.copy()))
        if self.entered:
            self.entered.set(); assert self.release.wait(5)
        if self.private and 'cookiesfrombrowser' not in self.params:
            raise RuntimeError('Private playlist: authentication required token=private-value')
        if self.params.get('skip_download'):
            return {'title': 'Collection', 'entries': [{'title': 'Selected video', 'webpage_url': 'https://youtube.test/video', 'playlist_index': 1}]}
        return {'title': 'Selected video', 'ext': 'mp4', 'formats': [
            {'format_id': 'v', 'url': 'internal', 'height': 720, 'ext': 'mp4', 'vcodec': 'avc1', 'acodec': 'aac'}]}
    def process_ie_result(self, info, download=True):
        for hook in self.params.get('progress_hooks', []):
            hook({'status': 'downloading', 'downloaded_bytes': 32, 'total_bytes': 64})
        output = Path(self.params['outtmpl'].replace('%(title)s', info['title']).replace('%(ext)s', 'mp4'))
        output.parent.mkdir(parents=True, exist_ok=True); output.write_bytes(b'fixture media')
        for hook in self.params.get('post_hooks', []): hook(str(output))
        return {**info, 'filepath': str(output)}
    def prepare_filename(self, info): return ''


@pytest.fixture
def service():
    FixtureYDL.calls = []; FixtureYDL.entered = None; FixtureYDL.release = None; FixtureYDL.private = False
    messages = []
    worker = BackendService(messages.append, runtime_factory=lambda: RuntimeSnapshot('fixture', 'Bundled', FixtureYDL))
    hello = send(worker, 'session.hello', {'supported_versions': ['1.0']}, hello=True)
    assert messages[0]['payload']['status'] == 'completed'
    assert messages[1]['type'] == 'session.ready'
    yield worker, messages
    if FixtureYDL.release: FixtureYDL.release.set()
    worker.close()


def send(worker, kind, payload, hello=False, job_id=None):
    raw = command(kind, payload, None if hello else worker.session_id, job_id)
    worker.handle(parse_command(json.dumps(raw).encode()))
    return raw['request_id']


def events(messages, kind):
    return [m for m in messages if m['type'] == kind and m['kind'] == 'event']


def test_inspect_reviewed_item_reuses_review_route_and_returns_only_metadata(service, monkeypatch):
    worker, messages = service
    calls = []

    def extract(value, proxy, provider, home, auth, browser, profile, cookies, *_args, **kwargs):
        calls.append((value, proxy, auth, browser, kwargs.get('single_video', False)))
        inspection = {'formats': [{'id': 'video1', 'height': 720, 'video': True, 'audio': False,
                                   'extension': 'mp4', 'url': 'https://fixture.test/token=private'}]}
        return [MediaItem('https://fixture.test/video?sig=private', 'Fixture', duration=125,
                          available_subtitles=['fr'], inspection=inspection)], auth

    monkeypatch.setattr('morgan_media_downloader.backend.service.analyse_with_authentication', extract)
    analysis = send(worker, 'analysis.start', {'inputs': ['https://fixture.test/playlist'], 'config': {
        'authentication_mode': 'Browser Cookies', 'cookies_browser': 'Firefox',
        'proxy': {'mode': 'Custom SOCKS5 Proxy', 'host': '127.0.0.1', 'port': 1080}}})
    assert worker.wait_idle(5)
    source = events(messages, 'analysis.item')[0]['source_id']
    wrong = send(worker, 'media.inspect', {'analysis_request_id': str(uuid4()), 'source_id': source})
    assert next(m for m in messages if m['request_id'] == wrong)['payload']['error']['code'] == 'analysis.selection_invalid'
    request = send(worker, 'media.inspect', {'analysis_request_id': analysis, 'source_id': source})
    assert worker.wait_idle(5)
    result, = [m for m in messages if m['request_id'] == request]
    assert result['payload']['status'] == 'completed'
    assert result['payload']['result'] == {'source_id': source, 'required_audio_language': True, 'exact_stream_selection': True,
        'duration_seconds': 125, 'available_subtitles': ['fr'], 'automatic_captions': [],
        'formats': [{'id': 'video1', 'height': 720, 'video': True, 'audio': False, 'extension': 'mp4',
                     'language': '', 'original': False, 'default': False, 'selectable': True,
                     'video_only': False, 'audio_only': False}],
        'formats_truncated': False}
    assert 'private' not in json.dumps(result)
    assert calls == [
        ('https://fixture.test/playlist', 'socks5h://127.0.0.1:1080', 'Browser Cookies', 'Firefox', False),
        ('https://fixture.test/video?sig=private', 'socks5h://127.0.0.1:1080', 'Browser Cookies', 'Firefox', True)]
    assert not worker.jobs


def test_cancelling_inflight_inspection_discards_results_and_does_not_repeat_extraction(service, monkeypatch):
    worker, messages = service
    entered, release = threading.Event(), threading.Event()
    calls = []

    def extract(value, *_args, **kwargs):
        calls.append(value)
        if kwargs.get('single_video'):
            entered.set()
            assert release.wait(5)
        return [MediaItem('https://fixture.test/video', 'Fixture')], 'None'

    monkeypatch.setattr('morgan_media_downloader.backend.service.analyse_with_authentication', extract)
    analysis = send(worker, 'analysis.start', {'inputs': ['https://fixture.test/playlist']})
    assert worker.wait_idle(5)
    source = events(messages, 'analysis.item')[0]['source_id']
    payload = {'analysis_request_id': analysis, 'source_id': source}
    request = command('media.inspect', payload, worker.session_id)
    try:
        parsed = parse_command(json.dumps(request).encode())
        worker.handle(parsed)
        assert entered.wait(5)
        worker.handle(parsed)
        concurrent = send(worker, 'media.inspect', payload)
        assert next(m for m in messages if m['request_id'] == concurrent)['payload']['error']['code'] == 'worker.capacity'
        send(worker, 'analysis.cancel', {'target_request_id': request['request_id']})
    finally:
        release.set()
    assert worker.wait_idle(5)
    replies = [m['payload'] for m in messages if m['request_id'] == request['request_id']]
    assert len(replies) == 1 and replies[0]['status'] == 'rejected'
    assert replies[0]['error']['code'] == 'inspection.cancelled'
    assert calls == ['https://fixture.test/playlist', 'https://fixture.test/video']


def test_inspection_does_not_return_metadata_for_a_different_verified_video(service, monkeypatch):
    worker, messages = service

    def extract(value, *_args, **kwargs):
        identity = 'v1:youtube:BBCDEFGHIJK' if kwargs.get('single_video') else 'v1:youtube:AbCdEF123_-'
        return [MediaItem('https://www.youtube.com/watch?v=AbCdEF123_-', 'Fixture', media_identity=identity)], 'None'

    monkeypatch.setattr('morgan_media_downloader.backend.service.analyse_with_authentication', extract)
    analysis = send(worker, 'analysis.start', {'inputs': ['https://fixture.test/playlist']})
    assert worker.wait_idle(5)
    source = events(messages, 'analysis.item')[0]['source_id']
    request = send(worker, 'media.inspect', {'analysis_request_id': analysis, 'source_id': source})
    assert worker.wait_idle(5)
    assert next(m for m in messages if m['request_id'] == request)['payload']['error']['code'] == 'inspection.identity_changed'


def test_inspection_metadata_caps_format_and_language_inventory():
    item = MediaItem('https://fixture.test/video', 'Fixture', available_subtitles=[f'x-{i}' for i in range(110)])
    item.inspection = {'formats': [{'id': str(i), 'audio': True, 'url': 'https://fixture.test/stream'} for i in range(256)]
                                  + [{'id': 'overflow'}]}
    result = inspection_payload(item, str(uuid4()))
    assert len(result['formats']) == 256
    assert result['formats'][-1]['id'] == '255'
    assert result['formats_truncated'] is True
    assert len(result['available_subtitles']) == 100
    assert 'fixture.test' not in json.dumps(result)


def test_inspection_marks_duplicate_format_ids_even_when_one_is_outside_the_response():
    item = MediaItem('https://fixture.test/video', 'Fixture')
    item.inspection = {'formats': [{'id': str(i), 'audio': True, 'video_codec': 'none'} for i in range(256)]
                                  + [{'id': '0', 'audio': True, 'video_codec': 'none'}]}
    result = inspection_payload(item, str(uuid4()))
    assert result['formats'][0]['id'] == '0' and result['formats'][0]['selectable'] is False
    assert result['formats'][1]['audio_only'] is True and result['formats'][1]['selectable'] is True


def test_capabilities_report_only_media_presence_not_discovery_paths(monkeypatch):
    monkeypatch.setattr('morgan_media_downloader.backend.service.find_binary',
                        lambda name: '/private/fixture/ffmpeg' if name == 'ffmpeg' else None)
    messages = []
    worker = BackendService(messages.append)
    send(worker, 'session.hello', {'supported_versions': ['1.0']}, hello=True)
    result = messages[0]['payload']['result']
    assert result['media_tools_present'] == {'ffmpeg': True, 'ffprobe': False}
    assert '/private/fixture/' not in json.dumps(messages)


@pytest.mark.parametrize(('label', 'expected'), [
    ('2026.12.20', '2026.12.20'),
    ('2026.12.20.123456', '2026.12.20.123456'),
    ('2026.12.20\n/private/path', None),
    (None, None),
])
def test_hello_reports_only_a_bounded_package_version_without_starting_the_engine(monkeypatch, label, expected):
    from yt_dlp import version

    monkeypatch.setattr(version, '__version__', label)
    messages = []

    def no_engine():
        pytest.fail('Hello must not initialize the downloader or provider')

    worker = BackendService(messages.append, runtime_factory=no_engine)
    send(worker, 'session.hello', {'supported_versions': ['1.0']}, hello=True)
    response, ready = messages
    for payload in (response['payload']['result'], ready['payload']):
        if expected is None:
            assert 'yt_dlp_package_version' not in payload
        else:
            assert payload['yt_dlp_package_version'] == expected


@pytest.mark.parametrize('case', ['verified', 'mismatch', 'cancelled', 'foreign', 'bad_database', 'sidecar', 'missing_sidecar'])
@pytest.mark.parametrize('key', ['v1:youtube:abcdefghijk', 'v1:vimeo:123456789', 'v1:dailymotion:kAb1Cd2Ef3'])
def test_native_transfer_shares_only_owned_terminal_archive_evidence(tmp_path, monkeypatch, case, key):
    volume = uuid4()
    output_dir = tmp_path / 'reserved'
    output_dir.mkdir()
    archive = tmp_path / 'downloads.sqlite3'
    if case == 'bad_database':
        archive.write_bytes(b'not a database')
    info = output_dir.stat()
    options = DownloadOptions(download_dir=str(output_dir), destination_device=info.st_dev, destination_inode=info.st_ino)
    job = DownloadJob(MediaItem('https://example.test/secret-source', 'Synthetic'), options)
    job.item.media_identity = key
    messages = []
    worker = BackendService(messages.append, runtime_factory=lambda: RuntimeSnapshot('fixture', 'Bundled', FixtureYDL),
                            shared_archive=archive)
    raw = command('jobs.cancel', {'expected_job_revision': 1}, worker.session_id, job.id)
    op = Operation(parse_command(json.dumps(raw).encode()), job=job, source_id=str(uuid4()), attempt_id=str(uuid4()))
    output = (tmp_path if case == 'foreign' else output_dir) / 'verified.wav'

    def download(job, _proxy, _provider, _home, _progress, stop, _runtime, _diagnostic):
        output.write_bytes(b'terminal media')
        job.output_file = str(output)
        job.final_files = [str(output)]
        if case in ('sidecar', 'missing_sidecar'):
            sidecar = output.with_suffix('.vtt')
            if case == 'sidecar':
                sidecar.write_bytes(b'WEBVTT\n')
            job.final_files.append(str(sidecar))
        job.resolved_media_identity = key if case != 'mismatch' else ''
        job.status = JobStatus.COMPLETED
        if case == 'cancelled':
            stop.set()
        return job

    monkeypatch.setattr('morgan_media_downloader.backend.service.download_job', download)
    monkeypatch.setattr('morgan_media_downloader.backend.service.capture_completion_baseline',
                        lambda path, stop: capture_completion_baseline(path, stop, volume_at=lambda _: volume))
    monkeypatch.setattr('morgan_media_downloader.backend.service.capture_output_set',
                        lambda paths, primary, stop: capture_output_set(paths, primary, stop, volume_at=lambda _: volume))
    worker._download(op, Configuration())
    assert op.finished
    assert bool(events(messages, 'job.cancelled')) == (case == 'cancelled')
    assert bool(events(messages, 'download.completed')) == (case != 'cancelled')
    if case == 'verified':
        db = Database(archive)
        try:
            assert db.load_jobs() == []
            location, = db.archive_locations([key])
            assert location.candidate.attempt_id == op.attempt_id
            assert location.baseline is not None and location.baseline.volume_id == volume
            assert check_archive_batch(db, [BatchEntry(key)], volume_at=lambda _: volume) == (Admission.EXISTING,)
        finally:
            db.close()
    elif case in ('sidecar', 'missing_sidecar'):
        assert events(messages, 'download.completed')[0]['payload']['final_files'] == [str(output), str(output.with_suffix('.vtt'))]
        db = Database(archive)
        try:
            location, = db.archive_locations([key])
            assert location.baseline is None
            expected = Admission.EXISTING if case == 'sidecar' else Admission.NEEDS_VERIFICATION
            assert check_archive_batch(db, [BatchEntry(key)], volume_at=lambda _: volume) == (expected,)
            assert (location.files is not None) == (case == 'sidecar')
        finally:
            db.close()
    elif case == 'bad_database':
        assert archive.read_bytes() == b'not a database'
        assert [event['payload']['safe_message'] for event in events(messages, 'diagnostic')] == [
            'Download archive could not be updated.']
        assert 'downloads.sqlite3' not in json.dumps(messages)
    else:
        assert not archive.exists()


@pytest.mark.parametrize('input,target', [
    ('ordinary text', 'ytsearch10:ordinary text'), (':ytwatchlater', ':ytwatchlater'),
    ('https://www.youtube.com/feed/watch_later', 'https://www.youtube.com/playlist?list=WL'),
    ('https://www.youtube.com/watch?v=fixture', 'https://www.youtube.com/watch?v=fixture'),
])
def test_analysis_uses_existing_parser_and_item_flow(service, input, target):
    worker, messages = service
    request_id = send(worker, 'analysis.start', {'inputs': [input]})
    assert worker.wait_idle(5)
    assert FixtureYDL.calls[0][0] == target
    assert [m['type'] for m in messages if m['request_id'] == request_id] == [
        'analysis.start', 'analysis.started', 'analysis.item', 'analysis.completed']
    item = events(messages, 'analysis.item')[0]
    assert item['payload']['item']['title'] == 'Selected video'
    assert item['payload']['item']['collection_title'] == 'Collection'
    assert item['source_id'] == item['payload']['item']['source_id']
    assert events(messages, 'analysis.completed')[0]['payload']['count'] == 1


def test_analysis_capacity_releases_only_failed_preview_sources(service, monkeypatch):
    worker, messages = service
    monkeypatch.setattr('morgan_media_downloader.backend.service.MAX_SESSION_ITEMS', 2)
    baseline = send(worker, 'analysis.start', {'inputs': ['baseline']})
    assert worker.wait_idle(5)
    first_id = events(messages, 'analysis.item')[0]['source_id']
    assert set(worker.sources) == {first_id}
    monkeypatch.setattr('morgan_media_downloader.backend.service.analyse_with_authentication',
                        lambda *args, **kwargs: ([MediaItem('https://example.test/item', 'Synthetic')] * 2, 'None'))
    request = send(worker, 'analysis.start', {'inputs': ['too many results']})
    assert worker.wait_idle(5)
    failures = events(messages, 'analysis.failed')
    assert failures[-1]['request_id'] == request
    assert failures[-1]['payload']['error']['code'] == 'analysis.capacity'
    assert request not in worker.completed_analyses
    assert baseline in worker.completed_analyses
    assert set(worker.sources) == {first_id}
    assert [m['type'] for m in messages if m['request_id'] == request] == [
        'analysis.start', 'analysis.started', 'analysis.item', 'analysis.failed']


def test_oversized_extractor_output_stops_mapping_at_remaining_worker_budget(service, monkeypatch):
    from morgan_media_downloader.downloader import analyse_target

    worker, messages = service
    monkeypatch.setattr('morgan_media_downloader.backend.service.MAX_SESSION_ITEMS', 3)
    baseline = send(worker, 'analysis.start', {'inputs': ['one prior result']})
    assert worker.wait_idle(5)
    first, = events(messages, 'analysis.item')
    consumed = []

    def extract(self, target, download=False):
        def entries():
            for index in range(10):
                consumed.append(index)
                yield None if index == 1 else {'title': f'Clip {index}', 'url': f'https://example.test/{index}'}
        return {'title': 'Synthetic playlist', 'entries': entries()}

    monkeypatch.setattr(FixtureYDL, 'extract_info', extract)
    request = send(worker, 'analysis.start', {'inputs': ['https://example.test/playlist']})
    assert worker.wait_idle(5)
    assert consumed == [0, 1, 2, 3]
    assert set(worker.sources) == {first['source_id']}
    assert worker.completed_analyses == {baseline}
    assert not [m for m in events(messages, 'analysis.item') if m['request_id'] == request]
    failed, = events(messages, 'analysis.failed')
    assert failed['request_id'] == request and failed['payload']['error']['code'] == 'analysis.capacity'

    # The Python fallback calls the same mapper without a worker budget.
    consumed.clear()
    fallback = analyse_target('https://example.test/playlist',
                              runtime=RuntimeSnapshot('fixture', 'Bundled', FixtureYDL))
    assert len(fallback) == 9 and consumed == list(range(10))


def test_spotify_mapping_stops_before_searching_more_tracks_after_overflow(service, monkeypatch):
    from morgan_media_downloader import downloader
    from morgan_media_downloader.spotify import SpotifyMetadata

    worker, messages = service
    monkeypatch.setattr('morgan_media_downloader.backend.service.MAX_SESSION_ITEMS', 1)
    monkeypatch.setattr(FixtureYDL, 'urlopen', lambda *args: None, raising=False)
    monkeypatch.setattr(downloader, 'fetch_public_metadata',
                        lambda *args, **kwargs: (SpotifyMetadata(f'Track {i}', 'Artist') for i in range(3)))
    searched = []

    def extract(self, target, download=False):
        searched.append(target)
        return {'entries': [{'title': 'First result'}, {'title': 'Overflow result'}]}

    monkeypatch.setattr(FixtureYDL, 'extract_info', extract)
    request = send(worker, 'analysis.start', {'inputs': ['https://open.spotify.com/playlist/fixture']})
    assert worker.wait_idle(5)
    assert searched == ['ytsearch10:Artist Track 0']
    assert not worker.sources and not events(messages, 'analysis.item')
    failed, = events(messages, 'analysis.failed')
    assert failed['request_id'] == request and failed['payload']['error']['code'] == 'analysis.capacity'


@pytest.mark.parametrize('size', [5000, 5001])
def test_worker_completes_full_native_playlist_or_rejects_overflow(service, monkeypatch, size):
    worker, messages = service
    monkeypatch.setattr('morgan_media_downloader.backend.service.analyse_with_authentication',
                        lambda *args, **kwargs: ((MediaItem(f'https://example.test/{i}', f'Clip {i}') for i in range(size)), 'None'))
    request = send(worker, 'analysis.start', {'inputs': ['https://example.test/playlist']})
    assert worker.wait_idle(10)
    items = events(messages, 'analysis.item')
    assert len(items) == 5000
    assert len({item['source_id'] for item in items}) == 5000
    assert [item['payload']['item']['title'] for item in items] == [f'Clip {i}' for i in range(5000)]
    if size == 5000:
        completed, = events(messages, 'analysis.completed')
        assert completed['request_id'] == request and completed['payload']['count'] == 5000
        assert len(worker.sources) == 5000
        assert not events(messages, 'analysis.failed')
    else:
        failure, = events(messages, 'analysis.failed')
        assert failure['request_id'] == request and failure['payload']['error']['code'] == 'analysis.capacity'
        assert not worker.sources
        assert not events(messages, 'analysis.completed')


@pytest.mark.parametrize(('finished_count', 'should_accept'), [(4999, True), (5000, False)])
def test_sequential_download_budget_can_finish_a_full_native_playlist(service, monkeypatch, tmp_path,
                                                                 finished_count, should_accept):
    worker, messages = service
    analysis = send(worker, 'analysis.start', {'inputs': ['https://example.test/playlist']})
    assert worker.wait_idle(5)
    source, = events(messages, 'analysis.item')
    # Model records retained from earlier attempts; only the final job runs.
    retired = Operation(worker.operations[analysis].command, finished=True)
    worker.jobs.update({str(i): retired for i in range(finished_count)})

    def finish(job, *_args):
        job.status = JobStatus.COMPLETED
        job.final_files = [str(tmp_path / 'Clip.mp4')]
        return job

    monkeypatch.setattr('morgan_media_downloader.backend.service.download_job', finish)
    request = send(worker, 'jobs.enqueue', {'analysis_request_id': analysis, 'source_ids': [source['source_id']],
                                            'options': {'download_dir': str(tmp_path)}})
    assert worker.wait_idle(5)
    response, = (m['payload'] for m in messages if m['request_id'] == request and m['kind'] == 'response')
    if should_accept:
        assert response['status'] == 'accepted'
        completed, = events(messages, 'download.completed')
        assert completed['request_id'] == request
    else:
        assert response['status'] == 'rejected' and response['error']['code'] == 'worker.capacity'
        assert not events(messages, 'download.completed')


def test_full_playlist_budget_still_rejects_a_fifth_active_download(service, monkeypatch, tmp_path):
    worker, messages = service
    monkeypatch.setattr('morgan_media_downloader.backend.service.analyse_with_authentication',
                        lambda *args, **kwargs: ([MediaItem(f'https://example.test/{i}', f'Clip {i}') for i in range(5)], 'None'))
    analysis = send(worker, 'analysis.start', {'inputs': ['https://example.test/playlist']})
    assert worker.wait_idle(5)
    sources = [item['source_id'] for item in events(messages, 'analysis.item')]
    release = threading.Event()

    def finish(job, *_args):
        assert release.wait(5)
        job.status = JobStatus.COMPLETED
        return job

    monkeypatch.setattr('morgan_media_downloader.backend.service.download_job', finish)
    try:
        requests = [send(worker, 'jobs.enqueue', {'analysis_request_id': analysis, 'source_ids': [source],
                                                  'options': {'download_dir': str(tmp_path)}})
                    for source in sources]
        responses = {m['request_id']: m['payload'] for m in messages if m['kind'] == 'response'}
        assert [responses[r]['status'] for r in requests] == ['accepted'] * 4 + ['rejected']
        assert responses[requests[-1]]['error']['code'] == 'worker.capacity'
    finally:
        release.set()
    assert worker.wait_idle(5)
    assert len(events(messages, 'download.completed')) == 4


@pytest.mark.parametrize(('outcome', 'terminal'), [
    ('complete', 'download.completed'), ('error', 'download.failed'), ('cancel', 'job.cancelled'),
])
def test_terminal_download_releases_job_payload_without_losing_request_replay(
        service, monkeypatch, tmp_path, outcome, terminal):
    import weakref

    worker, messages = service
    analysis = send(worker, 'analysis.start', {'inputs': ['one result']})
    assert worker.wait_idle(5)
    source, = events(messages, 'analysis.item')
    payload_refs = []
    late_callbacks = []

    def download(job, _proxy, _provider, _home, progress, stop, _runtime, diagnostic):
        payload_refs.append(weakref.ref(job))
        late_callbacks.append((progress, diagnostic))
        if outcome == 'error':
            raise RuntimeError('synthetic engine exception')
        if outcome == 'cancel':
            stop.set()
        job.status = JobStatus.COMPLETED
        return job

    monkeypatch.setattr('morgan_media_downloader.backend.service.download_job', download)
    raw = command('jobs.enqueue', {'analysis_request_id': analysis, 'source_ids': [source['source_id']],
                                   'options': {'download_dir': str(tmp_path)}}, worker.session_id)
    request = parse_command(json.dumps(raw).encode())
    worker.handle(request)
    assert worker.wait_idle(5)
    accepted, = [m for m in messages if m['request_id'] == request.request_id and m['kind'] == 'response']
    job_id = accepted['payload']['result']['jobs'][0]['job_id']
    finished, = events(messages, terminal)
    assert finished['job_id'] == job_id and finished['request_id'] == request.request_id
    assert len(payload_refs) == 1 and payload_refs[0]() is None

    progress, diagnostic = late_callbacks.pop()
    count = len(messages)
    progress(DownloadJob(MediaItem('https://example.test/late', 'Late fixture'), DownloadOptions()))
    diagnostic('test', 'Late fixture event', 'warning')
    assert len(messages) == count

    worker.handle(request)
    assert messages[-1]['payload'] == accepted['payload']
    assert len(payload_refs) == 1 and len(events(messages, terminal)) == 1
    cancel = send(worker, 'jobs.cancel', {'expected_job_revision': finished['job_revision']}, job_id=job_id)
    assert messages[-1]['request_id'] == cancel
    assert messages[-1]['payload']['error']['code'] == 'operation.not_active'


def test_private_auth_proxy_provider_preserved_by_real_policy(service):
    worker, messages = service; FixtureYDL.private = True
    # Ordinary private inputs still exercise Auto's public-first retry policy.
    # Watch Later is now an explicitly known account-only route, tested below.
    send(worker, 'analysis.start', {'inputs': ['https://www.youtube.com/watch?v=private-fixture'], 'config': {
        'authentication_mode': 'Auto', 'cookies_browser': 'Firefox', 'browser_profile': 'qa',
        'provider_url': 'http://127.0.0.1:4416',
        'proxy': {'mode': 'Custom SOCKS5 Proxy', 'host': '127.0.0.1', 'port': 1080}}})
    assert worker.wait_idle(5)
    assert len(FixtureYDL.calls) == 2
    options = FixtureYDL.calls[1][1]
    assert options['cookiesfrombrowser'] == ('firefox', 'qa', None, None)
    assert options['proxy'] == 'socks5h://127.0.0.1:1080'
    assert options['extractor_args']['youtubepot-bgutilhttp']['base_url'] == ['http://127.0.0.1:4416']
    assert events(messages, 'auth.required')
    assert events(messages, 'analysis.completed')[0]['payload']['effective_authentication'] == 'Auto -> Browser Cookies'
    assert 'private-value' not in json.dumps(messages)


def test_watch_later_worker_uses_configured_auth_before_extraction(service):
    worker, messages = service; FixtureYDL.private = True
    send(worker, 'analysis.start', {'inputs': [':ytwatchlater'], 'config': {
        'authentication_mode': 'Auto', 'cookies_browser': 'Firefox', 'browser_profile': 'qa'}})
    assert worker.wait_idle(5)
    assert len(FixtureYDL.calls) == 1
    assert FixtureYDL.calls[0][0] == ':ytwatchlater'
    assert FixtureYDL.calls[0][1]['cookiesfrombrowser'] == ('firefox', 'qa', None, None)
    assert events(messages, 'analysis.completed')[0]['payload']['effective_authentication'] == 'Auto -> Browser Cookies'


@pytest.mark.parametrize('inputs', [
    [':ytwatchlater'],
    ['https://www.youtube.com/feed/watch_later'],
    ['youtube.com/playlist?list=WL'],
    ['ordinary text', 'https://www.youtube.com/playlist?list=WL'],
])
def test_explicitly_signed_out_watch_later_reports_authentication_before_looking_up_any_input(service, inputs):
    worker, messages = service
    request = send(worker, 'analysis.start', {'inputs': inputs, 'config': {'authentication_mode': 'None'}})
    assert worker.wait_idle(5)
    assert [(m['kind'], m['type']) for m in messages if m['request_id'] == request] == [
        ('response', 'analysis.start'), ('event', 'analysis.started'),
        ('event', 'auth.required'), ('event', 'analysis.failed'),
    ]
    terminal, = events(messages, 'analysis.failed')
    assert terminal['payload']['error']['category'] == 'auth'
    assert not FixtureYDL.calls


@pytest.mark.parametrize('input,target', [
    ('Watch Later music', 'ytsearch10:Watch Later music'),
    ('https://www.youtube.com/playlist?list=PLpublicfixture', 'https://www.youtube.com/playlist?list=PLpublicfixture'),
])
def test_signed_out_public_inputs_still_reach_extraction(service, input, target):
    worker, messages = service
    send(worker, 'analysis.start', {'inputs': [input], 'config': {'authentication_mode': 'None'}})
    assert worker.wait_idle(5)
    assert [call[0] for call in FixtureYDL.calls] == [target]
    assert not events(messages, 'auth.required')
    assert events(messages, 'analysis.completed')[0]['payload']['effective_authentication'] == 'None'


def test_saved_companion_session_is_reused_by_reviewed_youtube_download(service, tmp_path, monkeypatch):
    from morgan_media_downloader.youtube_companion.storage import KeychainSessionStore

    monkeypatch.setattr(KeychainSessionStore, 'load', lambda _: {'cookies': [{
        'name': 'SID', 'value': 'synthetic-companion-value', 'domain': '.youtube.com', 'path': '/',
        'secure': True, 'httpOnly': True, 'hostOnly': False, 'session': False, 'expirationDate': 2147483647,
        'sameSite': 'lax', 'storeId': 'fixture',
    }]})
    original = FixtureYDL.extract_info

    def youtube_fixture(self, target, download=False):
        result = original(self, target, download)
        if self.params.get('skip_download'):
            result['entries'][0]['webpage_url'] = 'https://www.youtube.com/watch?v=synthetic01'
        return result

    monkeypatch.setattr(FixtureYDL, 'extract_info', youtube_fixture)
    worker, messages = service
    analysis = send(worker, 'analysis.start', {'inputs': [':ytwatchlater'], 'config': {
        'authentication_mode': 'YouTube Companion'}})
    assert worker.wait_idle(5)
    assert events(messages, 'analysis.completed')[0]['payload']['effective_authentication'] == 'YouTube Companion'
    source = events(messages, 'analysis.item')[0]['source_id']
    send(worker, 'jobs.enqueue', {'analysis_request_id': analysis, 'source_ids': [source],
        'options': {'download_dir': str(tmp_path), 'compatibility': 'Original / Best Available', 'verify_postprocessing': False}})
    assert worker.wait_idle(5)
    assert events(messages, 'download.completed')
    assert len(FixtureYDL.calls) >= 2
    assert all('synthetic-companion-value' in options['cookiefile'].getvalue()
               and 'cookiesfrombrowser' not in options for _, options in FixtureYDL.calls)
    assert 'synthetic-companion-value' not in json.dumps(messages)


@pytest.mark.parametrize('inputs', [
    ['https://youtube.com.example.test/watch?v=synthetic'],
    ['http://www.youtube.com/watch?v=synthetic'],
    ['https://user@www.youtube.com/watch?v=synthetic'],
    ['https://www.youtube.com:444/watch?v=synthetic'],
    ['ordinary text'],
    [':ytwatchlater', 'https://example.test/video'],
])
def test_companion_mode_rejects_non_youtube_inputs_without_reading_keychain(service, monkeypatch, inputs):
    from morgan_media_downloader.youtube_companion.storage import KeychainSessionStore

    reads = []
    monkeypatch.setattr(KeychainSessionStore, 'load', lambda _: reads.append(True))
    worker, messages = service
    request = send(worker, 'analysis.start', {'inputs': inputs, 'config': {'authentication_mode': 'YouTube Companion'}})
    assert worker.wait_idle(5)
    terminal, = events(messages, 'analysis.failed')
    assert terminal['request_id'] == request
    assert terminal['payload']['error']['code'] == 'auth.companion_scope'
    assert not reads and not FixtureYDL.calls


def test_companion_override_cannot_enqueue_a_non_youtube_result(service, tmp_path):
    worker, messages = service
    analysis = send(worker, 'analysis.start', {'inputs': ['https://example.test/video']})
    assert worker.wait_idle(5)
    source = events(messages, 'analysis.item')[0]['source_id']
    request = send(worker, 'jobs.enqueue', {'analysis_request_id': analysis, 'source_ids': [source],
        'options': {'download_dir': str(tmp_path)}, 'config': {'authentication_mode': 'YouTube Companion'}})
    assert worker.wait_idle(5)
    response, = [m for m in messages if m['request_id'] == request]
    assert response['payload']['status'] == 'rejected'
    assert response['payload']['error']['code'] == 'auth.companion_scope'
    assert list(tmp_path.iterdir()) == []


def test_missing_companion_does_not_fall_back_to_browser_or_anonymous_extraction(service, monkeypatch):
    from morgan_media_downloader.youtube_companion.storage import KeychainSessionStore

    monkeypatch.setattr(KeychainSessionStore, 'load', lambda _: None)
    worker, messages = service
    send(worker, 'analysis.start', {'inputs': [':ytwatchlater'], 'config': {'authentication_mode': 'YouTube Companion'}})
    assert worker.wait_idle(5)
    terminal, = events(messages, 'analysis.failed')
    assert terminal['payload']['error']['category'] == 'auth'
    assert not FixtureYDL.calls


def test_explicit_private_failure_is_safe_and_never_drops_auth(service, monkeypatch):
    worker, messages = service
    def fail(self, target, download=False):
        FixtureYDL.calls.append((target, self.params.copy()))
        raise RuntimeError('Private playlist: auth required cookie=private-value /private/cookies.txt')
    monkeypatch.setattr(FixtureYDL, 'extract_info', fail)
    send(worker, 'analysis.start', {'inputs': [':ytwatchlater'], 'config': {'authentication_mode': 'Browser Cookies'}})
    assert worker.wait_idle(5)
    assert len(FixtureYDL.calls) == 1
    assert events(messages, 'auth.failed')
    terminal, = events(messages, 'analysis.failed')
    assert terminal['payload']['error']['category'] == 'auth'
    assert 'private-value' not in json.dumps(messages) and '/private/cookies.txt' not in json.dumps(messages)


def test_analysis_cancel_waits_for_legacy_extraction_and_discards_late_items(service):
    worker, messages = service
    FixtureYDL.entered = threading.Event(); FixtureYDL.release = threading.Event()
    request = send(worker, 'analysis.start', {'inputs': ['waiting']})
    assert FixtureYDL.entered.wait(5)
    send(worker, 'analysis.cancel', {'target_request_id': request})
    assert not worker.wait_idle(.01)
    assert not events(messages, 'analysis.cancelled')
    FixtureYDL.release.set(); assert worker.wait_idle(5)
    assert events(messages, 'analysis.cancelled')[0]['request_id'] == request
    assert not events(messages, 'analysis.item') and not events(messages, 'analysis.completed')


def test_analysis_cancellation_releases_sources_already_emitted(service, monkeypatch):
    worker, messages = service
    entered, release = threading.Event(), threading.Event()
    calls = 0

    def analyse(*args, **kwargs):
        nonlocal calls
        calls += 1
        if calls == 2:
            entered.set()
            assert release.wait(5)
        return [MediaItem('https://example.test/item', 'Synthetic')], 'None'

    monkeypatch.setattr('morgan_media_downloader.backend.service.analyse_with_authentication', analyse)
    request = send(worker, 'analysis.start', {'inputs': ['first query', 'second query']})
    try:
        assert entered.wait(5)
        rows = events(messages, 'analysis.item')
        assert len(rows) == 1 and rows[0]['request_id'] == request
        assert set(worker.sources) == {rows[0]['source_id']}
        send(worker, 'analysis.cancel', {'target_request_id': request})
    finally:
        release.set()
    assert worker.wait_idle(5)
    assert events(messages, 'analysis.cancelled')[-1]['request_id'] == request
    assert len(events(messages, 'analysis.item')) == 1
    assert not worker.sources
    assert request not in worker.completed_analyses


def test_download_retains_job_identity_and_uses_existing_hooks(service, tmp_path):
    worker, messages = service
    analysis = send(worker, 'analysis.start', {'inputs': ['https://youtube.test/video']})
    assert worker.wait_idle(5)
    source_id = events(messages, 'analysis.item')[0]['source_id']
    download = send(worker, 'jobs.enqueue', {'analysis_request_id': analysis, 'source_ids': [source_id],
        'options': {'download_dir': str(tmp_path), 'compatibility': 'Original / Best Available', 'verify_postprocessing': False}})
    assert worker.wait_idle(5)
    started = events(messages, 'download.started')[0]
    progress = next(m for m in events(messages, 'download.progress') if m['payload']['downloaded_bytes'] == 32)
    completed = events(messages, 'download.completed')[0]
    assert started['job_id'] == progress['job_id'] == completed['job_id']
    assert started['attempt_id'] == completed['attempt_id']
    assert started['request_id'] == download
    assert progress['payload']['downloaded_bytes'] == 32
    assert completed['payload']['status'] == 'Completed'
    assert (tmp_path / 'Selected video.mp4').exists()


def test_duplicate_request_and_wrong_session_do_not_repeat_engine_work(service):
    worker, messages = service
    raw = command('analysis.start', {'inputs': ['search']}, worker.session_id)
    parsed = parse_command(json.dumps(raw).encode())
    worker.handle(parsed); assert worker.wait_idle(5); worker.handle(parsed)
    assert len(FixtureYDL.calls) == 1
    wrong = command('analysis.start', {'inputs': ['search']}, str(uuid4()))
    worker.handle(parse_command(json.dumps(wrong).encode()))
    assert messages[-1]['payload']['error']['code'] == 'session.mismatch'
    assert len(FixtureYDL.calls) == 1


def test_unknown_cancellation_target_and_shutdown_response(service):
    worker, messages = service
    send(worker, 'analysis.cancel', {'target_request_id': str(uuid4())})
    assert messages[-1]['payload']['status'] == 'rejected'
    shutdown = send(worker, 'session.shutdown', {})
    assert messages[-1]['request_id'] == shutdown and messages[-1]['payload']['status'] == 'completed'


def test_incomplete_download_is_never_reported_completed(service, tmp_path, monkeypatch):
    from morgan_media_downloader.models import JobStatus
    worker, messages = service
    analysis = send(worker, 'analysis.start', {'inputs': ['search']}); assert worker.wait_idle(5)
    def interrupted(job, *_):
        job.status = JobStatus.PAUSED
        return job
    monkeypatch.setattr('morgan_media_downloader.backend.service.download_job', interrupted)
    send(worker, 'jobs.enqueue', {'analysis_request_id': analysis,
        'source_ids': [events(messages, 'analysis.item')[0]['source_id']], 'options': {'download_dir': str(tmp_path)}})
    assert worker.wait_idle(5)
    assert events(messages, 'download.failed') and not events(messages, 'download.completed')


def test_download_auth_failure_is_preserved_in_terminal_error(service, tmp_path, monkeypatch):
    worker, messages = service
    analysis = send(worker, 'analysis.start', {'inputs': ['search']})
    assert worker.wait_idle(5)

    def denied(job, *_):
        job.status = JobStatus.FAILED
        job.error = 'Authentication required: private playlist cookie=fixture-secret'
        return job

    monkeypatch.setattr('morgan_media_downloader.backend.service.download_job', denied)
    send(worker, 'jobs.enqueue', {'analysis_request_id': analysis,
        'source_ids': [events(messages, 'analysis.item')[0]['source_id']], 'options': {'download_dir': str(tmp_path)}})
    assert worker.wait_idle(5)
    terminal, = events(messages, 'download.failed')
    assert terminal['payload']['error']['category'] == 'auth'
    assert 'fixture-secret' not in json.dumps(messages)


@pytest.mark.parametrize(('options', 'reason', 'code'), [
    ({'audio_language': 'pt-BR'}, 'Required audio language unavailable', 'download.audio_language_unavailable'),
    ({'video_format_id': 'v1'}, 'Selected stream unavailable', 'download.stream_unavailable'),
])
def test_download_explicit_stream_failure_preserves_safe_reason(service, tmp_path, monkeypatch, options, reason, code):
    worker, messages = service
    analysis = send(worker, 'analysis.start', {'inputs': ['search']})
    assert worker.wait_idle(5)

    def unavailable(job, *_):
        assert all(getattr(job.options, field) == value for field, value in options.items())
        job.status = JobStatus.FAILED
        job.failure_code = reason
        job.error = 'unavailable at /private/fixture-path'
        return job

    monkeypatch.setattr('morgan_media_downloader.backend.service.download_job', unavailable)
    request = send(worker, 'jobs.enqueue', {'analysis_request_id': analysis,
        'source_ids': [events(messages, 'analysis.item')[0]['source_id']],
        'options': {'download_dir': str(tmp_path), **options}})
    assert worker.wait_idle(5)
    terminal, = events(messages, 'download.failed')
    assert terminal['request_id'] == request
    assert terminal['payload']['error']['code'] == code
    assert 'fixture-path' not in json.dumps(messages)


def test_job_cancellation_uses_stable_id_and_waits_for_worker(service, tmp_path):
    worker, messages = service
    analysis = send(worker, 'analysis.start', {'inputs': ['search']}); assert worker.wait_idle(5)
    FixtureYDL.entered = threading.Event(); FixtureYDL.release = threading.Event()
    send(worker, 'jobs.enqueue', {'analysis_request_id': analysis,
        'source_ids': [events(messages, 'analysis.item')[0]['source_id']], 'options': {'download_dir': str(tmp_path)}})
    assert FixtureYDL.entered.wait(5)
    job_messages = [m for m in messages if m['job_id']]
    active = job_messages[-1]
    send(worker, 'jobs.cancel', {'expected_job_revision': active['job_revision']}, job_id=active['job_id'])
    assert not events(messages, 'job.cancelled')
    FixtureYDL.release.set(); assert worker.wait_idle(5)
    terminal = events(messages, 'job.cancelled')
    assert len(terminal) == 1 and terminal[0]['job_id'] == active['job_id']
    assert not events(messages, 'download.completed')


def test_reusing_request_id_for_shutdown_has_no_side_effect(service):
    worker, messages = service
    raw = command('session.shutdown', {}, worker.session_id)
    raw['request_id'] = messages[0]['request_id']
    assert worker.handle(parse_command(json.dumps(raw).encode())) is True
    assert worker.closed is False
    assert messages[-1]['payload']['error']['code'] == 'request.reused'


def test_reusing_request_id_with_different_payload_is_rejected(service):
    worker, messages = service
    raw = command('analysis.start', {'inputs': ['first']}, worker.session_id)
    worker.handle(parse_command(json.dumps(raw).encode())); assert worker.wait_idle(5)
    raw['payload']['inputs'] = ['second']
    worker.handle(parse_command(json.dumps(raw).encode()))
    assert messages[-1]['payload']['error']['code'] == 'request.reused'
    assert len(FixtureYDL.calls) == 1


def test_real_bundled_runtime_discovers_pinned_provider_without_network():
    import os
    import subprocess
    import sys
    root = Path(__file__).resolve().parents[1]
    script = """
import socket, sys, urllib.request
def offline(*args, **kwargs): raise AssertionError('No network allowed')
socket.create_connection = urllib.request.urlopen = offline
from morgan_media_downloader.backend.service import bundled_runtime
snapshot = bundled_runtime()
for module in ('getpot_bgutil', 'getpot_bgutil_http', 'getpot_bgutil_script'):
    assert 'yt_dlp_plugins.extractor.' + module in sys.modules, module
assert snapshot.source == 'Bundled'
"""
    result = subprocess.run([sys.executable, '-c', script], cwd=root,
                            env=dict(os.environ, PYTHONPATH=str(root / 'src')),
                            text=True, capture_output=True, timeout=15)
    assert result.returncode == 0, result.stderr
