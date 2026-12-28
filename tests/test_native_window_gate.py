from io import BytesIO
from hashlib import sha256
from pathlib import Path
import sqlite3
import sys
from types import SimpleNamespace
from urllib.error import HTTPError
from urllib.request import ProxyHandler, Request, build_opener
import wave

import pytest
from PIL import Image, ImageDraw

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import check_native_window


def fixture_png(width, height, marker):
    image = Image.new("RGB", (width, height), color="white")
    ImageDraw.Draw(image).rectangle((0, 0, width // 2, height // 2), fill=tuple(sha256(marker).digest()[:3]))
    with BytesIO() as stream:
        image.save(stream, format="PNG")
        return stream.getvalue()


def test_loopback_fixture_serves_one_generated_asset_without_auth(tmp_path):
    fixture = tmp_path / "fixture.mp4"
    fixture.write_bytes(b"synthetic media")
    opener = build_opener(ProxyHandler({}))
    with check_native_window.serve_download_fixture(fixture) as port:
        root = f"http://127.0.0.1:{port}"
        target = root + check_native_window.DOWNLOAD_FIXTURE_PATH
        with opener.open(Request(target, method="HEAD"), timeout=3) as response:
            assert response.headers.get_content_type() == "video/mp4"
            assert response.read() == b""
        with opener.open(target, timeout=3) as response:
            assert response.read() == b"synthetic media"
        second = root + check_native_window.BATCH_FIXTURE_PATH
        with opener.open(second, timeout=3) as response:
            assert response.read() == b"synthetic media"
        for request in (
            Request(root + "/unrelated"), Request(target, headers={"Cookie": "synthetic=1"}),
            Request(second, headers={"Authorization": "Bearer synthetic"}),
        ):
            with pytest.raises(HTTPError) as rejected:
                opener.open(request, timeout=3)
            assert rejected.value.code == 404
            rejected.value.close()


@pytest.mark.parametrize("progress", [bytes([5, 12, 94]), bytes([5, 94, 12])])
def test_media_probe_requires_worker_to_resolve_both_bundled_tools_and_convert(tmp_path, monkeypatch, progress):
    bundle = tmp_path / "MacOS"
    bundle.mkdir()
    (bundle / "MediaGrabberWorker").touch()
    calls = []

    def run(command, **kwargs):
        calls.append(Path(command[0]).name)
        assert kwargs["env"]["PATH"] == "/usr/bin:/bin"
        if command[0].endswith("MediaGrabberWorker"):
            assert command[1:] == ["--check-bundled-media-tools"]
            assert kwargs["env"]["MEDIAGRABBER_BUNDLE_PROBE"] == "1"
            assert kwargs["env"]["MEDIAGRABBER_BUNDLE_MEDIA_SAMPLE"] == "1"
            assert kwargs["env"]["MEDIAGRABBER_BUNDLE_CONVERSION_SAMPLE"] == "1"
            assert kwargs["env"]["MEDIAGRABBER_REQUIRE_EMBEDDED_MEDIA"] == "1"
            (tmp_path / "Synthetic Conversion Input.mkv").write_bytes(b"source")
            return SimpleNamespace(stdout='{"ffmpeg":true,"ffprobe":true,"aac":true,"conversion_fixture":true}')
        pytest.fail("Only the frozen worker should run the media tools")

    class Conversion:
        def __init__(self, command, **kwargs):
            assert command[0] == str(bundle / "MediaGrabberWorker")
            calls.append(command[1])
            assert kwargs["env"]["MEDIAGRABBER_LOCAL_CONVERSION"] == "1"
            assert kwargs["stdin"] == check_native_window.subprocess.PIPE
            source, destination = map(Path, command[2:4])
            preset = command[6:] or ["quicktime"]
            calls.append(preset[0])
            assert source.read_bytes() in (b"source", b"converted")
            assert not list(destination.iterdir())
            assert [int(value) for value in command[4:6]] == [destination.stat().st_dev, destination.stat().st_ino]
            self.rejected = preset == ["remux"] and source.suffix == ".mkv"
            if not self.rejected:
                (destination / "Converted.mp4").write_bytes(b"converted")
            self.stdout = BytesIO(bytes([5]) if self.rejected else progress)

        def __enter__(self):
            return self

        def __exit__(self, *args):
            self.stdout.close()

        def wait(self, *, timeout):
            assert timeout == 45
            return 3 if self.rejected else 0

    monkeypatch.setattr(check_native_window.subprocess, "run", run)
    monkeypatch.setattr(check_native_window.subprocess, "Popen", Conversion)
    if progress[-1] == 94:
        check_native_window.verify_media_tools(bundle, tmp_path)
    else:
        with pytest.raises(ValueError, match="valid conversion progress"):
            check_native_window.verify_media_tools(bundle, tmp_path)
    expected_presets = ["quicktime", "small-file", "remux", "remux"] if progress[-1] == 94 else ["quicktime"]
    assert calls == ["MediaGrabberWorker", *[part for preset in expected_presets for part in ("--convert-local", preset)]]


def test_smoke_refuses_symlink_or_nonempty_state_without_changing_it(tmp_path):
    state = tmp_path / "state"
    state.mkdir()
    link = tmp_path / "redirect"
    link.symlink_to(state, target_is_directory=True)
    with pytest.raises(ValueError, match="fresh absolute smoke state"):
        check_native_window.prepare_library_fixture(link)
    assert list(state.iterdir()) == []
    sentinel = state / "existing"
    sentinel.write_text("keep")
    with pytest.raises(ValueError, match="fresh absolute smoke state"):
        check_native_window.prepare_library_fixture(state)
    assert sentinel.read_text() == "keep"


@pytest.mark.parametrize(("problem", "message"), [
    (None, None),
    ("missing", "exactly 18"),
    ("same appearance", "Light and Dark captures are identical"),
    ("same workspace", "workspace captures are not distinct"),
    ("small", "capture too small"),
    ("corrupt", "missing or invalid PNG"),
])
def test_native_gate_requires_distinct_captures_at_all_requested_sizes(tmp_path, monkeypatch, problem, message):
    state = tmp_path / "state"
    state.mkdir()
    output = tmp_path / "captures"
    output.mkdir()
    monkeypatch.setenv("MEDIAGRABBER_SMOKE_STATE", str(state))
    monkeypatch.setenv("MEDIAGRABBER_SMOKE_OUTPUT", str(output))
    monkeypatch.setenv("MEDIAGRABBER_DEV_PYTHON", "/must-not-be-used")
    monkeypatch.delenv("GITHUB_SHA", raising=False)

    def launch(args, *, env, stdout, text, timeout):
        assert args == ["/fixture/MediaGrabber", "--native-window-smoke"]
        assert "MEDIAGRABBER_DEV_PYTHON" not in env
        assert stdout == check_native_window.subprocess.PIPE and text and timeout == 60
        with wave.open(str(state / "Synthetic Library Fixture.wav"), "rb") as fixture:
            assert (fixture.getnchannels(), fixture.getsampwidth(), fixture.getframerate(), fixture.getnframes()) == (1, 2, 8000, 8000)
        database = sqlite3.connect(state / "downloads.sqlite3")
        try:
            assert database.execute("SELECT status,title,output_file FROM jobs").fetchall() == [
                ("Completed", "Synthetic earlier download", str(state / "Synthetic Library Fixture.wav")),
            ]
            assert database.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall() == [("jobs",)]
        finally:
            database.close()
        for screen in ("download", "library", "history"):
            for theme in ("light", "dark"):
                for size in check_native_window.SIZES:
                    width, height = map(int, size.split("x"))
                    appearance = "light" if problem == "same appearance" else theme
                    workspace = "download" if problem == "same workspace" else screen
                    marker = f"{workspace}:{appearance}".encode()
                    path = output / f"{screen}-{theme}-{width}x{height}.png"
                    if screen == "library" and theme == "dark" and width == 900:
                        if problem == "missing":
                            continue
                        if problem == "small":
                            path.write_bytes(fixture_png(1, 1, marker))
                            continue
                        if problem == "corrupt":
                            path.write_bytes(b"not an image")
                            continue
                    path.write_bytes(fixture_png(width, height, marker))
        return check_native_window.subprocess.CompletedProcess(
            args, 0, "\n".join([*check_native_window.REQUIRED_NATIVE_CHECKS, "NATIVE_CONVERT workspace unavailable"]),
        )

    monkeypatch.setattr(check_native_window.subprocess, "run", launch)
    if problem is None:
        check_native_window.main("/fixture/MediaGrabber")
    else:
        with pytest.raises(ValueError, match=message):
            check_native_window.main("/fixture/MediaGrabber")


def test_media_capture_gate_also_requires_every_runtime_check_exactly_once():
    plain = "\n".join(check_native_window.REQUIRED_NATIVE_CHECKS)
    conversion = "\n".join(check_native_window.REQUIRED_CONVERSION_CHECKS)
    download = check_native_window.REQUIRED_DOWNLOAD_CHECK
    converted = plain + "\n" + conversion
    check_native_window.verify_runtime(plain + "\nNATIVE_CONVERT workspace unavailable", media_tools=False)
    check_native_window.verify_runtime(converted + "\n" + download + "\nNATIVE_CONVERT workspace available", media_tools=True)
    with pytest.raises(ValueError, match="runtime result: NATIVE_CONVERSION"):
        check_native_window.verify_runtime(plain, media_tools=True)
    with pytest.raises(ValueError, match="exactly one runtime result: NATIVE_CONVERSION"):
        check_native_window.verify_runtime(plain + "\n" + conversion + "\n" + conversion, media_tools=True)
    with pytest.raises(ValueError, match="runtime result: NATIVE_DOWNLOAD"):
        check_native_window.verify_runtime(converted, media_tools=True)
    with pytest.raises(ValueError, match="runtime result: NATIVE_DOWNLOAD"):
        check_native_window.verify_runtime(converted + "\n" + download + "\n" + download, media_tools=True)
    with pytest.raises(ValueError, match="Analysis-only smoke"):
        check_native_window.verify_runtime(plain + "\n" + download, media_tools=False)


@pytest.mark.parametrize("reported", ["", "0" * 40, "1" * 40, "1" * 40 + "\nNATIVE_BUILD " + "0" * 40])
def test_hosted_gate_requires_exactly_one_matching_running_app_revision(reported):
    plain = "\n".join([*check_native_window.REQUIRED_NATIVE_CHECKS, "NATIVE_CONVERT workspace unavailable"])
    log = plain + "\nNATIVE_PACKAGING none" + ("\nNATIVE_BUILD " + reported if reported else "")
    if reported == "1" * 40:
        check_native_window.verify_runtime(log, media_tools=False, expected_revision="1" * 40)
    else:
        with pytest.raises(ValueError, match="expected source revision"):
            check_native_window.verify_runtime(log, media_tools=False, expected_revision="1" * 40)


def test_hosted_gate_rejects_mismatched_or_missing_preview_packaging():
    revision = "1" * 40
    log = "\n".join([*check_native_window.REQUIRED_NATIVE_CHECKS, "NATIVE_CONVERT workspace unavailable",
                    f"NATIVE_BUILD {revision}"])
    for marker in ["", "\nNATIVE_PACKAGING embedded-worker", "\nNATIVE_PACKAGING none\nNATIVE_PACKAGING none"]:
        with pytest.raises(ValueError, match="expected preview packaging"):
            check_native_window.verify_runtime(log + marker, media_tools=False, expected_revision=revision)


@pytest.mark.parametrize("media_tools", [False, True])
def test_hosted_gate_requires_correct_conversion_availability_without_download_opt_in(media_tools):
    markers = set(check_native_window.REQUIRED_NATIVE_CHECKS)
    if media_tools:
        markers |= check_native_window.REQUIRED_CONVERSION_CHECKS | {check_native_window.REQUIRED_DOWNLOAD_CHECK}
    markers -= {"NATIVE_CONVERT workspace available", "NATIVE_CONVERT workspace unavailable"}
    base = "\n".join(markers)
    expected = "NATIVE_CONVERT workspace available" if media_tools else "NATIVE_CONVERT workspace unavailable"
    wrong = "NATIVE_CONVERT workspace unavailable" if media_tools else "NATIVE_CONVERT workspace available"
    check_native_window.verify_runtime(f"{base}\n{expected}", media_tools=media_tools)
    for contradictory in ("", wrong, f"{expected}\n{wrong}", f"{expected}\n{expected}"):
        with pytest.raises(ValueError, match="expected Convert workspace availability"):
            check_native_window.verify_runtime(f"{base}\n{contradictory}", media_tools=media_tools)


def test_native_download_workspace_gate_cannot_be_satisfied_by_direct_service_smoke():
    service_only = "\n".join([
        *check_native_window.REQUIRED_NATIVE_CHECKS,
        *check_native_window.REQUIRED_CONVERSION_CHECKS,
        check_native_window.REQUIRED_DOWNLOAD_CHECK,
        "NATIVE_CONVERT workspace available",
    ])
    assert check_native_window.verify_runtime(service_only, media_tools=True) is None
    with pytest.raises(ValueError, match="Download workspace completion"):
        check_native_window.verify_runtime(service_only, media_tools=True, require_download_workspace=True)

    marker = "NATIVE_DOWNLOAD workspace confirmed transfer retained in History"
    history = "NATIVE_HISTORY completed loopback transfer reached the mounted table"
    page = "NATIVE_DOWNLOAD table page=200 total=240"
    with pytest.raises(ValueError, match="completed transfer in the History table"):
        check_native_window.verify_runtime(
            f"{service_only}\n{marker}", media_tools=True, require_download_workspace=True,
        )
    check_native_window.verify_runtime(
        f"{service_only}\n{marker}\n{history}\n{page}\n{check_native_window.WORKSPACE_LIBRARY_RELINK_CHECK}"
        f"\nNATIVE_HISTORY refresh followed selection and restored a valid page\n{check_native_window.WORKSPACE_BATCH_CLEAR_CHECK}",
        media_tools=True, require_download_workspace=True,
    )
    with pytest.raises(ValueError, match="Download workspace completion"):
        check_native_window.verify_runtime(
            f"{service_only}\n{marker}\n{marker}\n{history}",
            media_tools=True, require_download_workspace=True,
        )
    with pytest.raises(ValueError, match="completed transfer in the History table"):
        check_native_window.verify_runtime(
            f"{service_only}\n{marker}\n{history}\n{history}",
            media_tools=True, require_download_workspace=True,
        )
    analysis_only = "\n".join([*check_native_window.REQUIRED_NATIVE_CHECKS, "NATIVE_CONVERT workspace unavailable"])
    with pytest.raises(ValueError, match="Analysis-only smoke"):
        check_native_window.verify_runtime(f"{analysis_only}\n{marker}", media_tools=False)
    with pytest.raises(ValueError, match="Analysis-only smoke"):
        check_native_window.verify_runtime(f"{analysis_only}\n{history}", media_tools=False)
    with pytest.raises(ValueError, match="Analysis-only smoke"):
        check_native_window.verify_runtime(f"{analysis_only}\n{check_native_window.WORKSPACE_LIBRARY_RELINK_CHECK}",
                                           media_tools=False)


@pytest.mark.parametrize("evidence", ["", "NATIVE_DOWNLOAD table page=1 total=1",
                                      "NATIVE_DOWNLOAD table page=200 total=240\nNATIVE_DOWNLOAD table page=1 total=1",
                                      "NATIVE_DOWNLOAD table page=200 total=240\nNATIVE_DOWNLOAD table page=200 total=240"])
def test_packaged_capture_requires_one_mounted_paginated_table_result(evidence):
    expected = "NATIVE_DOWNLOAD table page=200 total=240"
    log = "\n".join([
        *check_native_window.REQUIRED_NATIVE_CHECKS, *check_native_window.REQUIRED_CONVERSION_CHECKS,
        check_native_window.REQUIRED_DOWNLOAD_CHECK, check_native_window.WORKSPACE_DOWNLOAD_CHECK,
        check_native_window.WORKSPACE_HISTORY_CHECK, check_native_window.WORKSPACE_LIBRARY_RELINK_CHECK,
        "NATIVE_HISTORY refresh followed selection and restored a valid page", "NATIVE_CONVERT workspace available",
        check_native_window.WORKSPACE_BATCH_CLEAR_CHECK,
    ])
    check_native_window.verify_runtime(f"{log}\n{expected}", media_tools=True, require_download_workspace=True)
    with pytest.raises(ValueError, match="mounted Download results page"):
        check_native_window.verify_runtime(f"{log}\n{evidence}", media_tools=True, require_download_workspace=True)


@pytest.mark.parametrize("count", [0, 2])
def test_signed_workspace_gate_requires_exactly_one_mounted_library_relink(count):
    marker = "NATIVE_LIBRARY unavailable entry relinked without moving media"
    log = "\n".join([
        *check_native_window.REQUIRED_NATIVE_CHECKS, *check_native_window.REQUIRED_CONVERSION_CHECKS,
        check_native_window.REQUIRED_DOWNLOAD_CHECK, check_native_window.WORKSPACE_DOWNLOAD_CHECK,
        check_native_window.WORKSPACE_HISTORY_CHECK, "NATIVE_DOWNLOAD table page=200 total=240",
        "NATIVE_HISTORY refresh followed selection and restored a valid page", "NATIVE_CONVERT workspace available",
        check_native_window.WORKSPACE_BATCH_CLEAR_CHECK,
    ])
    check_native_window.verify_runtime(f"{log}\n{marker}", media_tools=True, require_download_workspace=True)
    with pytest.raises(ValueError, match="mounted Library relink"):
        check_native_window.verify_runtime("\n".join([log, *([marker] * count)]),
                                           media_tools=True, require_download_workspace=True)


@pytest.mark.parametrize("count", [0, 2])
def test_signed_workspace_gate_requires_mounted_history_refresh_evidence(count):
    marker = "NATIVE_HISTORY refresh followed selection and restored a valid page"
    log = "\n".join([
        *check_native_window.REQUIRED_NATIVE_CHECKS, *check_native_window.REQUIRED_CONVERSION_CHECKS,
        check_native_window.REQUIRED_DOWNLOAD_CHECK, check_native_window.WORKSPACE_DOWNLOAD_CHECK,
        check_native_window.WORKSPACE_HISTORY_CHECK, check_native_window.WORKSPACE_LIBRARY_RELINK_CHECK,
        "NATIVE_DOWNLOAD table page=200 total=240", "NATIVE_CONVERT workspace available",
        check_native_window.WORKSPACE_BATCH_CLEAR_CHECK,
    ])
    check_native_window.verify_runtime(f"{log}\n{marker}", media_tools=True, require_download_workspace=True)
    with pytest.raises(ValueError, match="mounted History refresh"):
        check_native_window.verify_runtime("\n".join([log, *([marker] * count)]),
                                           media_tools=True, require_download_workspace=True)
    analysis = "\n".join([*check_native_window.REQUIRED_NATIVE_CHECKS, "NATIVE_CONVERT workspace unavailable", marker])
    with pytest.raises(ValueError, match="Analysis-only smoke"):
        check_native_window.verify_runtime(analysis, media_tools=False)


def test_signed_workspace_requires_exactly_one_batch_clear_preservation_result():
    marker = "NATIVE_BATCH cleared 2 completed rows and kept both outputs and History"
    log = "\n".join([
        *check_native_window.REQUIRED_NATIVE_CHECKS, *check_native_window.REQUIRED_CONVERSION_CHECKS,
        check_native_window.REQUIRED_DOWNLOAD_CHECK, check_native_window.WORKSPACE_DOWNLOAD_CHECK,
        check_native_window.WORKSPACE_HISTORY_CHECK, check_native_window.WORKSPACE_LIBRARY_RELINK_CHECK,
        check_native_window.WORKSPACE_HISTORY_REFRESH_CHECK, check_native_window.WORKSPACE_PAGE_CHECK,
        "NATIVE_CONVERT workspace available",
    ])
    check_native_window.verify_runtime(f"{log}\n{marker}", media_tools=True, require_download_workspace=True)
    wrong_count = marker.replace("2", "1")
    for evidence in ("", f"{marker}\n{marker}", wrong_count, f"{marker}\n{wrong_count}"):
        with pytest.raises(ValueError, match="mounted batch clear"):
            check_native_window.verify_runtime(f"{log}\n{evidence}", media_tools=True, require_download_workspace=True)
    analysis = "\n".join([*check_native_window.REQUIRED_NATIVE_CHECKS, "NATIVE_CONVERT workspace unavailable", marker])
    with pytest.raises(ValueError, match="Analysis-only smoke"):
        check_native_window.verify_runtime(analysis, media_tools=False)
