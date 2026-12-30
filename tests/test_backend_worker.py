import io
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from morgan_media_downloader.backend.worker import run
from morgan_media_downloader.backend.protocol import MAX_FRAME_BYTES
from morgan_media_downloader.database import Database
from test_backend_protocol import command


ROOT = Path(__file__).resolve().parents[1]


@pytest.mark.parametrize(("bundled", "missing", "expected"), [
    (False, None, {"node": False, "solver_assets": True}),
    (True, "core.min.js", {"node": True, "solver_assets": False}),
    (True, "lib.min.js", {"node": True, "solver_assets": False}),
    (True, None, {"node": True, "solver_assets": True}),
])
def test_bundled_javascript_probe_requires_embedded_node_and_both_solver_assets(
    tmp_path, bundled, missing, expected,
):
    import yt_dlp_ejs

    fake_bin = tmp_path / "outside"
    fake_bin.mkdir()
    node = fake_bin / "node"
    node.write_text("#!/bin/sh\nprintf '%s\\n' v24.22.0\n")
    node.chmod(0o700)
    extraction = tmp_path / "extracted"
    (extraction / "bin").mkdir(parents=True)
    omitted = ("__pycache__", missing) if missing else ("__pycache__",)
    shutil.copytree(Path(yt_dlp_ejs.__file__).parent, extraction / "yt_dlp_ejs",
                    ignore=shutil.ignore_patterns(*omitted))
    if bundled:
        embedded = extraction / "bin/node"
        embedded.write_bytes(node.read_bytes())
        embedded.chmod(0o700)
    result = subprocess.run([sys.executable, "-I", "-B", "-c", """
import sys
sys.path[:0] = sys.argv[1:]
import backend_worker_launcher
sys.frozen = True
sys._MEIPASS = sys.argv[1]
raise SystemExit(backend_worker_launcher.report_bundled_javascript())
""", str(extraction), str(ROOT), str(ROOT / "src")], env={**os.environ, "PATH": str(fake_bin)},
        capture_output=True, text=True, timeout=15)
    assert result.returncode == (0 if all(expected.values()) else 1), result.stderr
    assert json.loads(result.stdout) == expected


def test_packaging_probe_uses_worker_resolver_and_reports_no_paths(tmp_path, monkeypatch, capsys):
    import backend_worker_launcher as launcher

    # Frozen lookup starts from a private extraction root, not the checkout's
    # resources/bin, which can contain developer staging tools.
    monkeypatch.setattr(launcher.sys, "frozen", True, raising=False)
    monkeypatch.setattr(launcher.sys, "_MEIPASS", str(tmp_path / "extracted"), raising=False)
    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr(launcher.sys, "executable", str(tmp_path / "MediaGrabberWorker"))
    for name in ("ffmpeg", "ffprobe"):
        tool = tmp_path / name
        tool.touch(mode=0o700)
    assert launcher.report_media_tools() == 0
    assert json.loads(capsys.readouterr().out) == {"ffmpeg": True, "ffprobe": True}
    monkeypatch.setenv("MEDIAGRABBER_REQUIRE_EMBEDDED_MEDIA", "1")
    assert launcher.report_media_tools() == 1
    assert json.loads(capsys.readouterr().out) == {"ffmpeg": False, "ffprobe": False}
    embedded = tmp_path / "extracted" / "bin"
    embedded.mkdir(parents=True)
    for name in ("ffmpeg", "ffprobe"):
        (tmp_path / name).rename(embedded / name)
    assert launcher.report_media_tools() == 0
    assert json.loads(capsys.readouterr().out) == {"ffmpeg": True, "ffprobe": True}
    (embedded / "ffprobe").unlink()
    assert launcher.report_media_tools() == 1
    assert json.loads(capsys.readouterr().out) == {"ffmpeg": True, "ffprobe": False}


def decoded(output):
    messages = [json.loads(line) for line in output.getvalue().splitlines()]
    assert [m['sequence'] for m in messages] == list(range(1, len(messages) + 1))
    return messages


def test_stream_hello_then_eof_exits_with_only_json():
    output = io.BytesIO()
    assert run(io.BytesIO(json.dumps(command()).encode() + b'\n'), output) == 0
    messages = decoded(output)
    assert messages[0]['kind'] == 'response' and messages[1]['type'] == 'session.ready'


@pytest.mark.parametrize('frame,code', [
    (b'{bad\n', 'protocol.invalid_json'), (b'\xff\n', 'protocol.invalid_json'),
    (b'a' * (MAX_FRAME_BYTES + 10) + b'\n', 'protocol.frame_too_large'),
    (b'[' * 10000 + b'0' + b']' * 10000 + b'\n', 'protocol.invalid_json'),
], ids=['invalid-json', 'invalid-utf8', 'oversized', 'deep-nesting'])
def test_bad_frame_then_valid_hello_recovers(frame, code):
    output = io.BytesIO()
    assert run(io.BytesIO(frame + json.dumps(command()).encode() + b'\n'), output) == 0
    messages = decoded(output)
    assert messages[0]['payload']['error']['code'] == code
    assert messages[-1]['type'] == 'session.ready'


def test_unknown_command_error_retains_valid_request_identity():
    raw = command('unknown', {})
    output = io.BytesIO(); run(io.BytesIO(json.dumps(raw).encode() + b'\n'), output)
    message = decoded(output)[0]
    assert message['request_id'] == raw['request_id']
    assert message['payload']['error']['code'] == 'protocol.unknown_command'


def test_three_invalid_frames_close_without_consuming_more_input():
    output = io.BytesIO(); run(io.BytesIO(b'{\n{\n{\n' + json.dumps(command()).encode() + b'\n'), output)
    assert len(decoded(output)) == 3


def launch(args=None):
    env = dict(os.environ, PYTHONPATH=str(ROOT / 'src'))
    return subprocess.Popen([sys.executable, *(args or ['-m', 'morgan_media_downloader.backend'])],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, env=env, cwd=ROOT)


def write(proc, raw):
    proc.stdin.write(json.dumps(raw) + '\n'); proc.stdin.flush()


def read(proc):
    # A TextIOWrapper may already hold the next line despite an empty OS pipe.
    import queue
    import threading
    result = queue.Queue()
    threading.Thread(target=lambda: result.put(proc.stdout.readline()), daemon=True).start()
    line = result.get(timeout=10)
    assert line, 'Worker exited unexpectedly'
    return json.loads(line)


def test_real_worker_subprocess_has_no_startup_network_or_qt_dependency():
    from yt_dlp import version

    proc = launch(['-c', "import socket, urllib.request; socket.create_connection = lambda *a, **k: (_ for _ in ()).throw(AssertionError('network')); urllib.request.urlopen = socket.create_connection; from morgan_media_downloader.backend.worker import main; import sys; assert not any(m.startswith('PySide6') for m in sys.modules); raise SystemExit(main())"])
    try:
        hello = command(); write(proc, hello)
        response = read(proc); ready = read(proc)
        assert response['request_id'] == hello['request_id']
        assert ready['type'] == 'session.ready'
        assert response['payload']['result']['yt_dlp_package_version'] == version.__version__
        assert ready['payload']['yt_dlp_package_version'] == version.__version__
        shutdown = command('session.shutdown', {}, ready['session_id']); write(proc, shutdown)
        final = read(proc)
        assert final['request_id'] == shutdown['request_id']
        stdout, stderr = proc.communicate(timeout=10)
        assert proc.returncode == 0 and stdout == '' and stderr == ''
    finally:
        if proc.poll() is None: proc.kill(); proc.communicate()


@pytest.mark.parametrize('entry', [
    ['-m', 'morgan_media_downloader.backend'],
    [str(ROOT / 'backend_worker_launcher.py')],
], ids=['module', 'native-bundle-launcher'])
def test_real_entry_point_eof_smoke(entry):
    result = subprocess.run([sys.executable, *entry],
                            input=json.dumps(command()) + '\n', text=True, capture_output=True,
                            cwd=ROOT, env=dict(os.environ, PYTHONPATH=str(ROOT / 'src')), timeout=10)
    assert result.returncode == 0
    assert [json.loads(line)['kind'] for line in result.stdout.splitlines()] == ['response', 'event']
    assert result.stderr == ''


def test_subprocess_fixture_uses_real_analysis_and_suppresses_library_noise():
    proc = launch([str(ROOT / 'tests/backend_subprocess_fixture.py')])
    try:
        write(proc, command()); read(proc); ready = read(proc)
        request = command('analysis.start', {'inputs': [':ytwatchlater']}, ready['session_id']); write(proc, request)
        messages = []
        while not messages or messages[-1]['type'] != 'analysis.completed':
            messages.append(read(proc))
        assert all(m['request_id'] == request['request_id'] for m in messages)
        assert [m['type'] for m in messages] == ['analysis.start', 'analysis.started', 'analysis.item', 'analysis.completed']
        assert 'private-value' not in json.dumps(messages)
        write(proc, command('session.shutdown', {}, ready['session_id'])); read(proc)
        stdout, stderr = proc.communicate(timeout=10)
        assert proc.returncode == 0 and stdout == '' and 'private-value' not in stderr
    finally:
        if proc.poll() is None: proc.kill(); proc.communicate()


def test_reported_duration_and_subtitle_sources_cross_the_real_worker():
    proc = launch([str(ROOT / 'tests/backend_subprocess_fixture.py')])
    try:
        write(proc, command()); read(proc); ready = read(proc)
        request = command('analysis.start', {'inputs': ['https://example.test/reported-details']}, ready['session_id'])
        write(proc, request)
        messages = [read(proc) for _ in range(4)]
        assert all(message['request_id'] == request['request_id'] for message in messages)
        assert [message['type'] for message in messages] == [
            'analysis.start', 'analysis.started', 'analysis.item', 'analysis.completed']
        item = messages[2]['payload']['item']
        assert item['duration_seconds'] == 125
        assert item['available_subtitles'] == ['fr']
        assert item['automatic_captions'] == ['de']
        inspect = command('media.inspect', {'analysis_request_id': request['request_id'],
                          'source_id': item['source_id']}, ready['session_id'])
        write(proc, inspect)
        response = read(proc)
        assert (response['type'], response['request_id']) == ('media.inspect', inspect['request_id'])
        assert response['payload']['status'] == 'completed'
        details = response['payload']['result']
        assert details['source_id'] == item['source_id']
        assert details['exact_stream_selection'] is True
        assert [(f['height'], f['video_only'], f['audio_only']) for f in details['formats']] == [
            (720, True, False), (None, False, True), (360, False, False)]
        assert 'fixture.test/stream' not in json.dumps(response)
        write(proc, command('session.shutdown', {}, ready['session_id'])); read(proc)
        stdout, stderr = proc.communicate(timeout=10)
        assert proc.returncode == 0 and stdout == '' and stderr == ''
    finally:
        if proc.poll() is None: proc.kill(); proc.communicate()


@pytest.mark.parametrize(('size', 'terminal'), [(5000, 'analysis.completed'), (5001, 'analysis.failed')])
def test_large_playlist_fixture_drains_real_worker_jsonl(size, terminal):
    proc = launch([str(ROOT / 'tests/backend_subprocess_fixture.py')])
    try:
        write(proc, command()); read(proc); ready = read(proc)
        analysis = command('analysis.start', {'inputs': [f'https://example.test/playlist-{size}']}, ready['session_id'])
        write(proc, analysis)
        # Drain with one reader and a bounded deadline instead of spawning
        # thousands of short-lived threads through read().
        import concurrent.futures

        def collect():
            messages = []
            for line in proc.stdout:
                message = json.loads(line)
                messages.append(message)
                if message['type'] in {'analysis.completed', 'analysis.failed'}:
                    return messages
                if len(messages) > 5003:
                    raise AssertionError('Fixture emitted more than its bounded result set')
            raise AssertionError('Worker exited before the terminal event')

        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
            try:
                messages = executor.submit(collect).result(timeout=15)
            except TimeoutError:
                proc.kill()
                raise
        assert all(message['request_id'] == analysis['request_id'] for message in messages)
        assert [message['type'] for message in messages[:2]] == ['analysis.start', 'analysis.started']
        items = messages[2:-1]
        assert messages[-1]['type'] == terminal
        if size == 5000:
            assert len(items) == 5000 and all(item['type'] == 'analysis.item' for item in items)
            assert [item['payload']['item']['title'] for item in items] == [f'Playlist clip {i}' for i in range(5000)]
            assert messages[-1]['payload']['count'] == 5000
        else:
            assert not items
            assert messages[-1]['payload']['error']['code'] == 'analysis.capacity'
        shutdown = command('session.shutdown', {}, ready['session_id'])
        write(proc, shutdown)
        assert read(proc)['request_id'] == shutdown['request_id']
        assert proc.communicate(timeout=10) == ('', '')
        assert proc.returncode == 0
    finally:
        if proc.poll() is None: proc.kill(); proc.communicate()


def test_distinct_batch_fixture_reports_three_ordered_identities(monkeypatch):
    monkeypatch.setenv("MEDIAGRABBER_FIXTURE_BATCH", "distinct")
    with launch([str(ROOT / 'tests/backend_transfer_fixture.py')]) as proc:
        write(proc, command()); read(proc); ready = read(proc)
        write(proc, command('analysis.start', {'inputs': ['https://example.test/reviewed-fixture']}, ready['session_id']))
        assert read(proc)['payload']['status'] == 'accepted'
        assert read(proc)['type'] == 'analysis.started'
        assert [read(proc)['payload']['item']['media_identity'] for _ in range(3)] == [
            'v1:youtube:AbCdEF123_-', 'v1:youtube:BBCDEFGHIJK', 'v1:youtube:CBCDEFGHIJK',
        ]
        assert read(proc)['type'] == 'analysis.completed'
        write(proc, command('session.shutdown', {}, ready['session_id']))
        assert read(proc)['payload']['status'] == 'completed'
        assert proc.communicate(timeout=10) == ('', '')


@pytest.mark.parametrize("outcome", ["complete", "cooperative-cancel", "failure", "auth"])
def test_reviewed_transfer_fixture_writes_only_requested_output(tmp_path, monkeypatch, outcome):
    interrupt = outcome == "cooperative-cancel"
    monkeypatch.setenv("MEDIAGRABBER_FIXTURE_INTERRUPT", "1" if interrupt else "0")
    monkeypatch.setenv("MEDIAGRABBER_FIXTURE_BATCH_FAILURE", {"failure": "1", "auth": "auth"}.get(outcome, "0"))
    archive = tmp_path / 'state' / 'downloads.sqlite3'
    monkeypatch.setenv('MEDIAGRABBER_SHARED_ARCHIVE', str(archive))
    proc = launch([str(ROOT / 'tests/backend_transfer_fixture.py')])
    try:
        write(proc, command()); read(proc); ready = read(proc)
        session = ready['session_id']
        assert ready['payload']['media_tools_present'] == {'ffmpeg': True, 'ffprobe': True}
        analysis = command('analysis.start', {'inputs': ['https://example.test/reviewed-fixture']}, session)
        write(proc, analysis)
        assert read(proc)['payload']['status'] == 'accepted'
        assert read(proc)['type'] == 'analysis.started'
        item = read(proc)
        assert item['type'] == 'analysis.item'
        assert item['payload']['item']['media_identity'] == 'v1:youtube:AbCdEF123_-'
        assert read(proc)['type'] == 'analysis.completed'
        identity = tmp_path.stat()
        job = command('jobs.enqueue', {
            'analysis_request_id': analysis['request_id'],
            'source_ids': [item['source_id']], 'options': {
                'download_dir': str(tmp_path), 'destination_device': identity.st_dev,
                'destination_inode': identity.st_ino,
            },
        }, session)
        write(proc, job)
        reply = read(proc)
        assert reply['payload']['status'] == 'accepted'
        transfer = read(proc)
        assert transfer['type'] == 'download.progress'
        if interrupt:
            job_id = reply['payload']['result']['jobs'][0]['job_id']
            assert transfer['job_id'] == job_id
            cancel = command('jobs.cancel', {'expected_job_revision': transfer['job_revision']},
                             session, job_id)
            write(proc, cancel)
            acknowledged = read(proc)
            assert acknowledged['request_id'] == cancel['request_id']
            assert acknowledged['payload']['status'] == 'accepted'
            finished = read(proc)
            assert finished['type'] == 'job.cancelled'
            assert finished['request_id'] == job['request_id']
            assert finished['payload']['retained_files'] is True
            assert (tmp_path / 'reviewed-fixture.mp4.part').read_bytes() == b'synthetic partial'
            assert not (tmp_path / 'reviewed-fixture.mp4').exists()
            assert not archive.exists()
            write(proc, command('session.shutdown', {}, session)); read(proc)
            assert proc.communicate(timeout=10) == ('', '')
            assert proc.returncode == 0
            return
        if outcome == "auth":
            auth = read(proc)
            assert auth['type'] == 'auth.failed'
        finished = read(proc)
        if outcome in {"failure", "auth"}:
            accepted_job, = reply['payload']['result']['jobs']
            assert finished['type'] == 'download.failed'
            assert finished['request_id'] == job['request_id']
            assert finished['source_id'] == item['source_id']
            assert finished['job_id'] == accepted_job['job_id']
            assert finished['attempt_id'] == accepted_job['attempt_id']
            assert finished['payload']['error']['code'] == ('auth.failed' if outcome == 'auth' else 'download.failed')
            assert 'private fixture text' not in json.dumps(finished)
            assert not (tmp_path / 'reviewed-fixture.mp4').exists()
            write(proc, command('session.shutdown', {}, session)); read(proc)
            assert proc.communicate(timeout=10) == ('', '')
            assert proc.returncode == 0
            return
        assert finished['type'] == 'download.completed'
        assert finished['request_id'] == job['request_id']
        path = tmp_path / 'reviewed-fixture.mp4'
        assert finished['payload']['final_files'] == [str(path)]
        assert path.read_bytes() == b'synthetic transfer'
        db = Database(archive)
        try:
            candidate, = db.archive_candidates(['v1:youtube:AbCdEF123_-'])
            assert candidate.path == str(path)
            assert candidate.attempt_id == reply['payload']['result']['jobs'][0]['attempt_id']
            assert db.load_jobs() == []
        finally:
            db.close()
        write(proc, command('session.shutdown', {}, session)); read(proc)
        assert proc.communicate(timeout=10) == ('', '')
        assert proc.returncode == 0
    finally:
        if proc.poll() is None: proc.kill(); proc.communicate()
