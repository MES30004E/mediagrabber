import subprocess
import errno
import os
import sys
from pathlib import Path
from threading import Event

import pytest

from morgan_media_downloader import local_converter
from morgan_media_downloader.backend import local_conversion
from morgan_media_downloader.media_verification import inspect_media
from morgan_media_downloader.local_converter import analyse_local_video, convert_local_video, default_conversion_output


ROOT = Path(__file__).resolve().parents[1]
FFMPEG = ROOT / "resources" / "bin" / "ffmpeg"


def test_packaging_fixture_preserves_alternate_audio_and_subtitles(tmp_path, monkeypatch):
    from backend_worker_launcher import _make_conversion_fixture

    monkeypatch.chdir(tmp_path)
    assert _make_conversion_fixture(str(FFMPEG))
    source = tmp_path / "Synthetic Conversion Input.mkv"
    output = tmp_path / "verified.mp4"
    original = source.read_bytes()
    convert_local_video(str(source), str(output))
    assert [(s["type"], s["codec"]) for s in inspect_media(str(output))["streams"]] == [
        ("video", "h264"), ("audio", "aac"), ("audio", "aac"), ("subtitle", "mov_text"),
    ]
    assert source.read_bytes() == original


@pytest.mark.parametrize(("preset", "input_codec", "expected_codec"), [
    ("quicktime", "mpeg4", "h264"),
    ("small-file", "mpeg4", "hevc"),
    ("remux", "libx264", "h264"),
    ("remux", "mpeg4", None),
])
def test_native_presets_with_real_media(tmp_path, preset, input_codec, expected_codec):
    source = tmp_path / "original.mkv"
    dest = tmp_path / "reserved"
    dest.mkdir()
    identity = dest.stat()
    subprocess.run([str(FFMPEG), "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=10",
                    "-t", "0.5", "-c:v", input_codec, str(source)], check=True, timeout=10)
    original = source.read_bytes()
    if expected_codec is None:
        with pytest.raises(local_converter.InvalidConversionPlan):
            local_conversion.convert_in_reserved_folder(str(source), str(dest), identity.st_dev, identity.st_ino,
                                                        preset=preset)
        assert list(dest.iterdir()) == []
    else:
        local_conversion.convert_in_reserved_folder(str(source), str(dest), identity.st_dev, identity.st_ino,
                                                    preset=preset)
        result = dest / "Converted.mp4"
        assert list(dest.iterdir()) == [result]
        assert [s["codec"] for s in inspect_media(str(result))["streams"] if s["type"] == "video"] == [expected_codec]
    assert source.read_bytes() == original


@pytest.mark.parametrize(("height", "expected_height", "subtitles"), [(800, 720, "strip"), (64, 64, "keep")])
def test_native_conversion_settings_cap_resolution_and_control_subtitles(tmp_path, height, expected_height, subtitles):
    source = tmp_path / "original.mkv"
    captions = tmp_path / "captions.srt"
    captions.write_text("1\n00:00:00,000 --> 00:00:00,400\nSynthetic subtitle\n", encoding="utf-8")
    dest = tmp_path / "reserved"
    dest.mkdir()
    identity = dest.stat()
    subprocess.run([str(FFMPEG), "-v", "error", "-f", "lavfi", "-i", f"testsrc2=size=96x{height}:rate=10",
                    "-i", str(captions), "-t", "0.5", "-c:v", "libx264", "-c:s", "srt", str(source)],
                   check=True, timeout=10)
    original = source.read_bytes()
    local_conversion.convert_in_reserved_folder(str(source), str(dest), identity.st_dev, identity.st_ino,
                                                resolution="720p", subtitles=subtitles)
    details = inspect_media(str(dest / "Converted.mp4"))
    assert [s["height"] for s in details["streams"] if s["type"] == "video"] == [expected_height]
    assert [s["codec"] for s in details["streams"] if s["type"] == "subtitle"] == (
        ["mov_text"] if subtitles == "keep" else []
    )
    assert source.read_bytes() == original


def test_local_h264_opus_converts_only_audio_and_preserves_input(tmp_path):
    source = tmp_path / "input.mkv"; output = tmp_path / "Movie - macOS.mp4"
    subprocess.run([str(FFMPEG), "-hide_banner", "-loglevel", "error", "-y",
                    "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=10",
                    "-f", "lavfi", "-i", "sine=frequency=440", "-t", "0.2",
                    "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "libopus", str(source)], check=True)
    events = []; result = convert_local_video(str(source), str(output), progress=events.append)
    assert source.exists() and output.exists() and result["compatibility"]["verified"]
    assert any("Audio -> AAC" in item for item in result["conversions"])
    assert not any("Video -> H.264" in item for item in result["conversions"])
    assert events[-1] == {"stage": "Completed", "progress": 100}
    assert analyse_local_video(str(output))["compatibility"]["verified"]


def test_default_output_never_selects_input_and_avoids_existing_file(tmp_path):
    source = tmp_path / "Movie.mp4"; source.write_bytes(b"source")
    first = Path(default_conversion_output(str(source))); first.write_bytes(b"existing")
    assert default_conversion_output(str(source)).endswith("Movie - converted 2.mp4")


def test_converter_reports_insufficient_space_before_launch(tmp_path, monkeypatch):
    source = tmp_path / "input.mp4"
    source.write_bytes(b"source")
    monkeypatch.setattr(local_converter, "inspect_media", lambda *args, **kwargs: {"size": 10})
    monkeypatch.setattr(local_converter, "detect_ffmpeg_encoders", lambda _: {})
    monkeypatch.setattr(local_converter.shutil, "disk_usage", lambda _: type("Usage", (), {"free": 0})())
    monkeypatch.setattr(local_converter.subprocess, "Popen", lambda *args, **kwargs: pytest.fail("encoder started"))
    with pytest.raises(OSError) as failure:
        convert_local_video(str(source), str(tmp_path / "output.mp4"), ffmpeg="unused")
    assert failure.value.errno == errno.ENOSPC
    assert list(tmp_path.iterdir()) == [source]


def test_cancellation_reaps_encoder_and_removes_partial_output(tmp_path, monkeypatch):
    source = tmp_path / "original.mp4"
    source.write_bytes(b"original")
    output = tmp_path / "converted.mp4"
    child_pid = tmp_path / "child.pid"
    stop = Event()
    monkeypatch.setattr(local_converter, "inspect_media", lambda *args, **kwargs: {
        "duration": 1, "size": 8,
        "streams": [{"type": "video", "codec": "h264"}, {"type": "audio", "codec": "aac"}],
    })
    monkeypatch.setattr(local_converter, "detect_ffmpeg_encoders", lambda *_: {"H.264 / AVC": True, "AAC": True})
    monkeypatch.setattr(local_converter, "_build_command", lambda source, partial, *rest: [
        sys.executable, "-c",
        "import os, pathlib, signal, sys, time\n"
        "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
        "pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\n"
        "pathlib.Path(sys.argv[2]).write_bytes(b'partial')\n"
        "sys.stderr.buffer.write(b'x' * 200_000); sys.stderr.flush()\n"
        "print('progress=continue', flush=True)\n"
        "time.sleep(5)\n",
        str(child_pid), str(partial),
    ])

    def progress(event):
        if "elapsed" in event:
            stop.set()

    with pytest.raises(local_converter.ConversionCancelled):
        convert_local_video(str(source), str(output), progress=progress, ffmpeg="unused", cancelled=stop)
    assert stop.is_set()
    with pytest.raises(ProcessLookupError):
        os.kill(int(child_pid.read_text()), 0)
    assert source.read_bytes() == b"original"
    assert not output.exists()
    assert not list(tmp_path.glob(".*.convert-*"))
