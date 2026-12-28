from hashlib import sha256
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys

import pytest

from test_native_window_gate import fixture_png


REVISION = "a" * 40
SCRIPT = Path(__file__).resolve().parents[1] / "scripts/check_native_window.py"


def preview(tmp_path, *, revision=REVISION, packaging="none"):
    bundle = tmp_path / "MediaGrabber.app"
    executable = bundle / "Contents/MacOS/MediaGrabber"
    executable.parent.mkdir(parents=True)
    (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.mediagrabber.preview", "CFBundleExecutable": "MediaGrabber",
        "MediaGrabberBuildPurpose": "development-preview", "MediaGrabberSourceRevision": revision,
        "MediaGrabberMediaPackaging": packaging,
    }))
    executable.write_text("synthetic executable")
    executable.chmod(0o700)
    worker = executable.with_name("MediaGrabberWorker")
    worker.write_text("synthetic worker")
    worker.chmod(0o700)
    return bundle, executable


@pytest.mark.parametrize(("packaging", "count"), [("none", 18), ("embedded-worker", 30)])
def test_private_review_retains_only_validated_frames_and_revision(tmp_path, monkeypatch, packaging, count):
    import check_native_window as gate
    bundle, executable = preview(tmp_path, packaging=packaging)
    original = (bundle / "Contents/Info.plist").read_bytes()
    monkeypatch.setenv("MEDIAGRABBER_DEV_ROOT", "/must-not-be-used")
    monkeypatch.setenv("GH_TOKEN", "synthetic-token")
    monkeypatch.setenv("XDG_CONFIG_HOME", "/must-not-be-used")
    monkeypatch.setenv("GITHUB_SHA", "b" * 40)
    directories = []
    media = packaging == "embedded-worker"

    def prepare_media(bin_path, state):
        assert bin_path == executable.parent
        converted = state / "Synthetic Conversion Result" / "Converted.mp4"
        converted.parent.mkdir()
        converted.write_bytes(b"synthetic media")

    if media:
        monkeypatch.setattr(gate, "verify_media_tools", prepare_media)

    def run(args, *, env, cwd, stdout, text, timeout):
        assert args == [str(executable), "--native-window-smoke"]
        expected = {"HOME", "CFFIXED_USER_HOME", "PATH", "TMPDIR", "GITHUB_SHA",
                    "MEDIAGRABBER_SMOKE_OUTPUT", "MEDIAGRABBER_SMOKE_STATE"}
        if media:
            expected.add("MEDIAGRABBER_SMOKE_DOWNLOAD_PORT")
        assert set(env) == expected
        state, home, captures = map(Path, (env["MEDIAGRABBER_SMOKE_STATE"], env["HOME"], env["MEDIAGRABBER_SMOKE_OUTPUT"]))
        assert home == Path(env["CFFIXED_USER_HOME"]) == cwd
        assert set(home.iterdir()) == set()
        assert (state / "Synthetic Library Fixture.wav").is_file()
        assert env["GITHUB_SHA"] == REVISION and env["PATH"] == "/usr/bin:/bin"
        directories.extend((state, home, captures))
        workspaces = ("download", "library", "history")
        if media:
            workspaces += ("convert", "batch")
        for workspace in workspaces:
            for theme in ("light", "dark"):
                for size in ("720x520", "900x650", "1180x820"):
                    width, height = map(int, size.split("x"))
                    name = f"{workspace}-{theme}-{size}.png"
                    (captures / name).write_bytes(fixture_png(width, height, name.encode()))
        markers = [*gate.REQUIRED_NATIVE_CHECKS, gate.CONVERT_AVAILABILITY[media],
                   f"NATIVE_PACKAGING {packaging}", f"NATIVE_BUILD {REVISION}"]
        if media:
            markers += [*gate.REQUIRED_CONVERSION_CHECKS, gate.REQUIRED_DOWNLOAD_CHECK,
                        gate.WORKSPACE_DOWNLOAD_CHECK, gate.WORKSPACE_HISTORY_CHECK, gate.WORKSPACE_PAGE_CHECK,
                        gate.WORKSPACE_LIBRARY_RELINK_CHECK, gate.WORKSPACE_HISTORY_REFRESH_CHECK,
                        gate.WORKSPACE_BATCH_CLEAR_CHECK]
        return subprocess.CompletedProcess(args, 0, "\n".join(markers))

    monkeypatch.setattr(subprocess, "run", run)
    output = tmp_path / "review"
    gate.run_private_review(bundle, output, REVISION)
    manifest = json.loads((output / "review.json").read_text())
    assert manifest["source_revision"] == REVISION and manifest["packaging"] == packaging
    assert manifest["capture_count"] == count and manifest["human_review_completed"] is False
    assert len(list(output.glob("*.png"))) == count
    assert len(list(output.glob("batch-*.png"))) == (6 if media else 0)
    assert len(manifest["frames"]) == count
    for frame in manifest["frames"]:
        assert frame["sha256"] == sha256((output / frame["file"]).read_bytes()).hexdigest()
    assert all(not folder.exists() for folder in directories)
    assert (bundle / "Contents/Info.plist").read_bytes() == original
    assert os.stat(output).st_mode & 0o077 == 0


@pytest.mark.parametrize("defect", ["wrong revision", "bundle output", "existing output", "symlink worker", "unsupported packaging"])
def test_private_review_refuses_mismatched_bundle_or_unsafe_paths_before_launch(tmp_path, monkeypatch, defect):
    from check_native_window import run_private_review
    bundle, executable = preview(tmp_path, revision="b" * 40 if defect == "wrong revision" else REVISION,
                                 packaging="unknown" if defect == "unsupported packaging" else "none")
    output = tmp_path / "review"
    if defect == "bundle output":
        output = bundle / "Contents/review"
    elif defect == "existing output":
        output.mkdir()
        (output / "keep").write_text("original")
    elif defect == "symlink worker":
        worker = executable.with_name("MediaGrabberWorker")
        worker.unlink()
        worker.symlink_to(executable)
    monkeypatch.setattr(subprocess, "run", lambda *args, **kwargs: pytest.fail("Invalid preview was launched"))
    with pytest.raises(ValueError):
        run_private_review(bundle, output, REVISION)
    if defect == "existing output":
        assert (output / "keep").read_text() == "original"
    else:
        assert not output.exists()


def test_private_review_never_exports_partial_captures_on_failed_launch(tmp_path, monkeypatch):
    from check_native_window import run_private_review
    bundle, _ = preview(tmp_path)
    output = tmp_path / "review"

    def run(args, *, env, **kwargs):
        captures = Path(env["MEDIAGRABBER_SMOKE_OUTPUT"])
        (captures / "partial.png").write_bytes(b"not a complete review")
        return subprocess.CompletedProcess(args, 1, "")

    monkeypatch.setattr(subprocess, "run", run)
    with pytest.raises(subprocess.CalledProcessError):
        run_private_review(bundle, output, REVISION)
    assert not output.exists()


def test_cli_requires_both_private_review_arguments(tmp_path):
    command = [sys.executable, str(SCRIPT), "/not-run", "--review-output", str(tmp_path / "review")]
    run = subprocess.run(command, capture_output=True, text=True, timeout=10)
    assert run.returncode == 2 and "--expected-revision" in run.stderr
