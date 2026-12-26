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


def test_private_review_retains_only_validated_frames_and_revision(tmp_path, monkeypatch):
    from check_native_window import REQUIRED_NATIVE_CHECKS, run_private_review
    bundle, executable = preview(tmp_path)
    original = (bundle / "Contents/Info.plist").read_bytes()
    monkeypatch.setenv("MEDIAGRABBER_DEV_ROOT", "/must-not-be-used")
    monkeypatch.setenv("GH_TOKEN", "synthetic-token")
    monkeypatch.setenv("XDG_CONFIG_HOME", "/must-not-be-used")
    monkeypatch.setenv("GITHUB_SHA", "b" * 40)
    directories = []

    def run(args, *, env, cwd, stdout, text, timeout):
        assert args == [str(executable), "--native-window-smoke"]
        assert set(env) == {"HOME", "CFFIXED_USER_HOME", "PATH", "TMPDIR", "GITHUB_SHA",
                            "MEDIAGRABBER_SMOKE_OUTPUT", "MEDIAGRABBER_SMOKE_STATE"}
        state, home, captures = map(Path, (env["MEDIAGRABBER_SMOKE_STATE"], env["HOME"], env["MEDIAGRABBER_SMOKE_OUTPUT"]))
        assert home == Path(env["CFFIXED_USER_HOME"]) == cwd
        assert set(home.iterdir()) == set()
        assert (state / "Synthetic Library Fixture.wav").is_file()
        assert env["GITHUB_SHA"] == REVISION and env["PATH"] == "/usr/bin:/bin"
        directories.extend((state, home, captures))
        for workspace in ("download", "library", "history"):
            for theme in ("light", "dark"):
                for size in ("720x520", "900x650", "1180x820"):
                    width, height = map(int, size.split("x"))
                    name = f"{workspace}-{theme}-{size}.png"
                    (captures / name).write_bytes(fixture_png(width, height, name.encode()))
        markers = [*REQUIRED_NATIVE_CHECKS, "NATIVE_CONVERT workspace unavailable",
                   "NATIVE_PACKAGING none", f"NATIVE_BUILD {REVISION}"]
        return subprocess.CompletedProcess(args, 0, "\n".join(markers))

    monkeypatch.setattr(subprocess, "run", run)
    output = tmp_path / "review"
    run_private_review(bundle, output, REVISION)
    manifest = json.loads((output / "review.json").read_text())
    assert manifest["source_revision"] == REVISION and manifest["packaging"] == "none"
    assert manifest["capture_count"] == 18 and manifest["human_review_completed"] is False
    assert len(list(output.glob("*.png"))) == 18
    assert len(manifest["frames"]) == 18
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
