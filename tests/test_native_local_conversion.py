from pathlib import Path
import errno
import os
import subprocess
import sys
from threading import Event

import pytest

from morgan_media_downloader.backend import local_conversion


def test_native_conversion_uses_existing_engine_and_keeps_original(tmp_path, monkeypatch):
    source = tmp_path / 'original.mov'
    source.write_bytes(b'original')
    destination = tmp_path / 'reserved'
    destination.mkdir()
    identity = destination.stat()

    def convert(path, output, profile, *, cancelled=None, progress=None):
        assert Path(path) == source and profile == 'macOS / QuickTime'
        Path(output).write_bytes(b'verified output')

    monkeypatch.setattr(local_conversion, 'convert_local_video', convert)
    name = 'Original — 🎬 Converted.mp4'
    local_conversion.convert_in_reserved_folder(str(source), str(destination), identity.st_dev, identity.st_ino,
                                                output_name=name)
    assert list(destination.iterdir()) == [destination / name]
    assert (destination / name).read_bytes() == b'verified output'
    assert source.read_bytes() == b'original'


def test_native_conversion_never_overwrites_a_file_that_appears_during_conversion(tmp_path, monkeypatch):
    source = tmp_path / 'original.mov'
    source.write_bytes(b'original')
    destination = tmp_path / 'reserved'
    destination.mkdir()
    identity = destination.stat()
    existing = destination / 'Converted.mp4'

    def convert(path, output, profile, *, cancelled=None, progress=None):
        Path(output).write_bytes(b'verified output')
        existing.write_bytes(b'keep')

    monkeypatch.setattr(local_conversion, 'convert_local_video', convert)
    with pytest.raises(FileExistsError):
        local_conversion.convert_in_reserved_folder(str(source), str(destination), identity.st_dev, identity.st_ino)
    assert existing.read_bytes() == b'keep'
    assert list(destination.iterdir()) == [existing]
    assert source.read_bytes() == b'original'


def test_native_conversion_rejects_wrong_reservation_before_engine(tmp_path, monkeypatch):
    source = tmp_path / 'original.mov'
    source.write_bytes(b'original')
    monkeypatch.setattr(local_conversion, 'convert_local_video', lambda *args: pytest.fail('engine should not start'))
    with pytest.raises(ValueError, match='reserved output folder changed'):
        local_conversion.convert_in_reserved_folder(str(source), str(tmp_path), 0, 0)


def test_native_conversion_does_not_publish_or_clean_up_at_replaced_path(tmp_path, monkeypatch):
    source = tmp_path / "original.mov"
    source.write_bytes(b"original")
    destination = tmp_path / "reserved"
    destination.mkdir()
    renamed = tmp_path / "moved"
    identity = destination.stat()

    def convert(path, output, profile, *, cancelled=None, progress=None):
        pending = Path(output)
        pending.write_bytes(b"verified output")
        destination.rename(renamed)
        destination.mkdir()
        (destination / pending.name).write_bytes(b"unrelated")

    monkeypatch.setattr(local_conversion, "convert_local_video", convert)
    with pytest.raises(local_conversion.ReservationChanged, match="reserved output folder changed"):
        local_conversion.convert_in_reserved_folder(str(source), str(destination), identity.st_dev, identity.st_ino)
    assert list(renamed.iterdir()) == []
    assert [p.read_bytes() for p in destination.iterdir()] == [b"unrelated"]
    assert source.read_bytes() == b"original"


def test_native_conversion_does_not_publish_when_cancelled_after_verification(tmp_path, monkeypatch):
    source = tmp_path / 'original.mov'
    source.write_bytes(b'original')
    destination = tmp_path / 'reserved'
    destination.mkdir()
    identity = destination.stat()
    stop = Event()

    def convert(path, output, profile, *, cancelled, progress=None):
        Path(output).write_bytes(b'verified output')
        cancelled.set()

    monkeypatch.setattr(local_conversion, 'convert_local_video', convert)
    with pytest.raises(local_conversion.ConversionCancelled):
        local_conversion.convert_in_reserved_folder(str(source), str(destination), identity.st_dev, identity.st_ino,
                                                    cancelled=stop)
    assert list(destination.iterdir()) == []
    assert source.read_bytes() == b'original'


def test_native_worker_cancels_when_owner_closes_stdin():
    root = Path(__file__).resolve().parents[1]
    script = '''
import runpy, sys
from morgan_media_downloader.backend import local_conversion
def wait_for_owner(*args, cancelled, progress, preset, resolution, subtitles, output_name):
    assert (preset, resolution, subtitles) == ('small-file', '720p', 'strip')
    assert output_name == 'Original - Converted.mp4'
    for value in (5, 30, 30, 10, "private path", True, 99, 100):
        progress({"progress": value, "stage": "/private/source.mov"})
    assert cancelled.wait(5), "owner EOF did not reach the conversion"
    raise local_conversion.ConversionCancelled()
local_conversion.convert_in_reserved_folder = wait_for_owner
sys.argv = ['backend_worker_launcher.py', '--convert-local', '/original', '/reserved', '1', '1', 'small-file', '720p', 'strip',
            'Original - Converted.mp4']
runpy.run_path(sys.argv[0], run_name='__main__')
'''
    result = subprocess.run([sys.executable, '-c', script], cwd=root, input=b'', capture_output=True,
                            env={**os.environ, 'PYTHONPATH': str(root / 'src'),
                                 'MEDIAGRABBER_LOCAL_CONVERSION': '1'}, timeout=10)
    assert (result.returncode, result.stdout, result.stderr) == (2, bytes([5, 30, 99]), b'')


def test_unknown_native_preset_never_reaches_input():
    with pytest.raises(ValueError, match="Unknown native conversion preset"):
        local_conversion.convert_in_reserved_folder("/original", "/reserved", 1, 1, preset="arbitrary")


@pytest.mark.parametrize("options", [
    {"preset": "remux", "resolution": "720p"},
    {"resolution": "custom"},
    {"subtitles": "extract"},
])
def test_native_conversion_rejects_unsupported_options_before_opening_input(options):
    with pytest.raises(ValueError, match="Invalid native conversion options"):
        local_conversion.convert_in_reserved_folder("/original", "/reserved", 1, 1, **options)


@pytest.mark.parametrize("name", ["../outside.mp4", "/absolute.mp4", "sub/file.mp4", "bad\\path.mp4",
                                  ".hidden.mp4", "bad\x00.mp4", "wrong.mov", "🎬" * 45 + ".mp4"])
def test_native_conversion_rejects_invalid_output_names_before_opening_input(name):
    with pytest.raises(ValueError, match="Invalid native conversion output name"):
        local_conversion.convert_in_reserved_folder("/original", "/reserved", 1, 1, output_name=name)


@pytest.mark.parametrize(("failure", "status"), [
    ("FileExistsError('/private/output.mp4')", 4),
    ("OSError(errno.ENOSPC, '/private/output.mp4')", 5),
    ("OSError(errno.EDQUOT, '/private/output.mp4')", 5),
    ("local_conversion.ReservationChanged('/private/folder')", 6),
    ("OSError(errno.EIO, '/private/output.mp4')", 1),
])
def test_native_worker_emits_only_safe_failure_status(failure, status):
    root = Path(__file__).resolve().parents[1]
    script = f"""
import errno, runpy, sys
from morgan_media_downloader.backend import local_conversion
def fail(*args, **options):
    raise {failure}
local_conversion.convert_in_reserved_folder = fail
sys.argv = ['backend_worker_launcher.py', '--convert-local', '/original', '/reserved', '1', '1']
runpy.run_path(sys.argv[0], run_name='__main__')
"""
    result = subprocess.run([sys.executable, '-c', script], cwd=root, input=b'', capture_output=True,
                            env={**os.environ, 'PYTHONPATH': str(root / 'src'),
                                 'MEDIAGRABBER_LOCAL_CONVERSION': '1'}, timeout=10)
    assert (result.returncode, result.stdout, result.stderr) == (status, b'', b'')
