"""Sign-in sources, checks and cookie isolation. Synthetic data only."""
import http.server
import json
import sqlite3
import threading
import time

import pytest
from yt_dlp import YoutubeDL

from morgan_media_downloader import auth
from morgan_media_downloader.backend.protocol import ProtocolError, parse_command
from morgan_media_downloader.backend import service as service_module
from morgan_media_downloader.job_diagnostics import classify_failure
from morgan_media_downloader.models import DownloadJob, DownloadOptions, JobStatus, MediaItem
from morgan_media_downloader.yt_runtime import RuntimeSnapshot
from test_backend_protocol import command
from test_backend_service import events, send, service  # noqa: F401 (fixture)


def response(messages, request_id):
    return next(m for m in reversed(messages) if m['kind'] == 'response' and m['request_id'] == request_id)


def chrome_home(tmp_path):
    root = tmp_path / 'Library/Application Support/Google/Chrome'
    for name in ('Default', 'Profile 2'):
        (root / name).mkdir(parents=True)
    (root / 'Local State').write_text(json.dumps({'profile': {'info_cache': {
        'Default': {'name': 'Personal'}, 'Profile 2': {'name': 'Work\n\x07 account'}}}}))
    return tmp_path


def firefox_fixture(tmp_path, name, rows):
    profile = tmp_path / name
    profile.mkdir()
    with sqlite3.connect(profile / 'cookies.sqlite') as database:
        database.execute('CREATE TABLE moz_cookies (host TEXT, name TEXT, value TEXT, path TEXT, '
                         'expiry INTEGER, isSecure INTEGER, originAttributes TEXT)')
        database.executemany('INSERT INTO moz_cookies VALUES (?, ?, ?, "/", ?, 0, "")',
                             [(host, key, value, int(time.time()) + 3600) for host, key, value in rows])
    return profile


def test_sources_list_named_profiles_without_opening_cookie_databases(service, tmp_path, monkeypatch):
    worker, messages = service
    home = chrome_home(tmp_path)
    monkeypatch.setattr(auth.Path, 'home', lambda: home)
    monkeypatch.setattr(service_module, 'discover_browsers',
                        lambda: auth.discover_browsers(home, applications=[]))
    monkeypatch.setattr(sqlite3, 'connect', lambda *_a, **_k: pytest.fail('Cookie database opened'))
    request = send(worker, 'auth.sources', {})
    payload = response(messages, request)['payload']
    assert payload == {'status': 'completed', 'result': {'browsers': [{'name': 'Chrome', 'profiles': [
        {'id': 'Default', 'name': 'Personal'}, {'id': 'Profile 2', 'name': 'Work account'}]}]}}


def test_sources_bound_profiles_and_omit_the_unnamed_default(service, monkeypatch):
    worker, messages = service
    monkeypatch.setattr(service_module, 'discover_browsers', lambda: [
        auth.BrowserSource('Safari', None), auth.BrowserSource('Edge', None)])
    monkeypatch.setattr(service_module, 'browser_profiles', lambda name: [('Default', '')] if name == 'Safari' else [
        ('n' * 500, f'Profile {i}') for i in range(200)] + [('bad', 'x\x00y')])
    result = response(messages, send(worker, 'auth.sources', {}))['payload']['result']['browsers']
    assert result[0] == {'name': 'Safari', 'profiles': []}
    assert len(result[1]['profiles']) == 64
    assert all(len(p['name']) <= 128 for p in result[1]['profiles'])


def test_check_uses_only_the_chosen_source_and_returns_only_a_state(service, monkeypatch):
    worker, messages = service
    calls = []

    def verify(mode, browser, profile, cookies_file, proxy, runtime, provider_url, provider_home):
        calls.append((mode, browser, profile, cookies_file, proxy))
        return auth.YouTubeConnection('authenticated', 'cookie=private-value', True)

    monkeypatch.setattr(service_module, 'verify_youtube_connection', verify)
    request = send(worker, 'auth.check', {'config': {
        'authentication_mode': 'Browser Cookies', 'cookies_browser': 'Firefox', 'browser_profile': 'qa',
        'proxy': {'mode': 'Custom SOCKS5 Proxy', 'host': '127.0.0.1', 'port': 1080}}})
    assert worker.wait_idle(5)
    assert calls == [('Browser Cookies', 'Firefox', 'qa', '', 'socks5h://127.0.0.1:1080')]
    assert response(messages, request)['payload'] == {'status': 'completed', 'result': {'state': 'authenticated'}}
    assert 'private-value' not in json.dumps(messages)


@pytest.mark.parametrize('mode', ['None', 'Auto'])
def test_check_rejects_modes_without_an_explicit_source(service, monkeypatch, mode):
    worker, messages = service
    monkeypatch.setattr(service_module, 'verify_youtube_connection', lambda *_: pytest.fail('Network used'))
    request = send(worker, 'auth.check', {'config': {'authentication_mode': mode}})
    assert response(messages, request)['payload']['error']['code'] == 'auth.check_unsupported'


def test_check_unknown_state_or_exception_is_unavailable(service, monkeypatch):
    worker, messages = service
    config = {'config': {'authentication_mode': 'Browser Cookies'}}
    monkeypatch.setattr(service_module, 'verify_youtube_connection',
                        lambda *_: auth.YouTubeConnection('future private detail', ''))
    first = send(worker, 'auth.check', config)
    assert worker.wait_idle(5)

    def explode(*_):
        raise RuntimeError('/Users/private/path')
    monkeypatch.setattr(service_module, 'verify_youtube_connection', explode)
    second = send(worker, 'auth.check', config)
    assert worker.wait_idle(5)
    for request in (first, second):
        assert response(messages, request)['payload']['result'] == {'state': 'unavailable'}
    assert 'private' not in json.dumps(messages)


def test_only_one_check_runs_and_cancellation_discards_its_result(service, monkeypatch):
    worker, messages = service
    entered, release = threading.Event(), threading.Event()

    def verify(*_):
        entered.set()
        assert release.wait(5)
        return auth.YouTubeConnection('authenticated', '')

    monkeypatch.setattr(service_module, 'verify_youtube_connection', verify)
    config = {'config': {'authentication_mode': 'YouTube Companion'}}
    first = send(worker, 'auth.check', config)
    assert entered.wait(5)
    second = send(worker, 'auth.check', config)
    assert response(messages, second)['payload']['error']['code'] == 'worker.capacity'
    send(worker, 'analysis.cancel', {'target_request_id': first})
    release.set()
    assert worker.wait_idle(5)
    assert response(messages, first)['payload']['error']['code'] == 'auth.check_cancelled'


@pytest.mark.parametrize('kind,payload', [
    ('auth.sources', {'browser': 'Chrome'}), ('auth.check', {}), ('auth.check', {'config': {'cookies': 'x'}})])
def test_sign_in_commands_reject_unknown_or_missing_fields(kind, payload):
    with pytest.raises(ProtocolError):
        parse_command(json.dumps(command(kind, payload)).encode())


def test_missing_profile_is_reported_as_unreadable_cookies_without_fallback(service, tmp_path):
    worker, messages = service
    worker.runtime_factory = lambda: RuntimeSnapshot('test', 'Bundled', YoutubeDL)
    missing = tmp_path / 'private-profile'
    missing.mkdir()
    send(worker, 'analysis.start', {'inputs': ['http://127.0.0.1:9/video'], 'config': {
        'authentication_mode': 'Browser Cookies', 'cookies_browser': 'Firefox', 'browser_profile': str(missing)}})
    assert worker.wait_idle(20)
    failed = events(messages, 'analysis.failed')
    assert [m['payload']['error']['code'] for m in failed] == ['auth.cookies_unavailable']
    assert not events(messages, 'analysis.completed')
    assert 'private-profile' not in json.dumps(messages)


@pytest.mark.parametrize('content', [None, 'not a cookie export'])
def test_unusable_cookie_export_is_reported_as_unreadable_cookies(service, tmp_path, content):
    worker, messages = service
    export = tmp_path / 'cookies.txt'
    if content is not None:
        export.write_text(content)
    send(worker, 'analysis.start', {'inputs': ['https://example.test/video'], 'config': {
        'authentication_mode': 'Imported cookies.txt', 'cookies_file': str(export)}})
    assert worker.wait_idle(5)
    assert events(messages, 'analysis.failed')[0]['payload']['error']['code'] == 'auth.cookies_unavailable'


def test_blocked_cookie_database_is_not_blamed_on_the_destination():
    class CookieLoadError(Exception):
        pass
    try:
        try:
            raise PermissionError("[Errno 1] Permission denied: '/Users/private/Cookies.binarycookies'")
        except PermissionError:
            raise CookieLoadError('failed to load cookies')
    except CookieLoadError as error:
        try:
            raise RuntimeError('Permission denied') from error
        except RuntimeError as wrapped:
            result = classify_failure(wrapped, stage='Analysis')
    assert result['code'] == 'Cookies unavailable'
    assert 'destination' not in result['friendly'].casefold()
    assert classify_failure(PermissionError('Permission denied'))['code'] == 'Destination unavailable'


def test_download_with_unreadable_cookies_stops_for_sign_in(service, tmp_path, monkeypatch):
    worker, messages = service
    send(worker, 'analysis.start', {'inputs': ['https://youtube.test/video'], 'config': {'authentication_mode': 'None'}})
    assert worker.wait_idle(5)
    item = events(messages, 'analysis.item')[0]

    def unreadable(job, *_):
        job.status = JobStatus.FAILED
        job.failure_code = 'Cookies unavailable'
        job.error = 'The selected cookies could not be read.'
        return job

    monkeypatch.setattr(service_module, 'download_job', unreadable)
    send(worker, 'jobs.enqueue', {'analysis_request_id': item['request_id'], 'source_ids': [item['source_id']],
                                 'options': {'download_dir': str(tmp_path)}})
    assert worker.wait_idle(5)
    error = events(messages, 'download.failed')[0]['payload']['error']
    assert (error['code'], error['category']) == ('auth.cookies_unavailable', 'auth')


def test_each_profile_sends_its_own_cookies_and_only_to_the_matching_site(tmp_path):
    """The real yt-dlp jar, a real loopback request, and two made-up profiles."""
    received = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            received.append(self.headers.get('Cookie') or '')
            self.send_response(200)
            self.end_headers()

        def log_message(self, *_):
            pass

    first = firefox_fixture(tmp_path, 'first', [('127.0.0.1', 'session', 'first'), ('.other.test', 'session', 'other')])
    second = firefox_fixture(tmp_path, 'second', [('.other.test', 'session', 'other')])
    with http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        for mode, profile in (('Browser Cookies', first), ('Browser Cookies', second), ('None', first)):
            options = auth.authentication_options(mode, 'Firefox', str(profile))
            with YoutubeDL({'quiet': True, 'proxy': '', **options}) as engine:
                engine.urlopen(f'http://127.0.0.1:{server.server_port}/').read()
        server.shutdown()
    assert received == ['session=first', '', '']
