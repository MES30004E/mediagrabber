import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from stage_native_preview import stage
from scripts.roundtrip_native_preview import fingerprint, roundtrip


@pytest.mark.parametrize("working_directory", ["swift", "."])
def test_hosted_native_worker_includes_runtime_discoverable_provider(tmp_path, working_directory):
    root = Path(__file__).resolve().parents[1]
    workflow = (root / ".github/workflows/migration-validation.yml").read_text()
    # Consume the workflow's worker data mapping as a disposable extraction
    # tree, then exercise the actual loader without the checkout on sys.path.
    worker_commands = re.findall(r"python -m PyInstaller[^\n]*--name MediaGrabberWorker[^\n]*\n(?:[^\n]*\\\n)*[^\n]*", workflow)
    assert len(worker_commands) == 2
    command = worker_commands[0 if working_directory == "swift" else 1]
    for source, target in re.findall(r'--add-data "([^:"]+):([^\"]+)"', command):
        shutil.copytree(root / working_directory / source, tmp_path / target)
    probe = subprocess.run([sys.executable, "-I", "-B", "-c", """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from morgan_media_downloader import downloader
from morgan_media_downloader.backend.service import bundled_runtime
from morgan_media_downloader.yt_runtime import ProviderCompatibilityError
sys._MEIPASS = str(Path.cwd())
downloader.__file__ = str(Path.cwd() / 'morgan_media_downloader' / 'downloader.py')
try:
    print(bundled_runtime().source)
except ProviderCompatibilityError as error:
    print(type(error).__name__)
""", str(root / "src")], cwd=tmp_path, capture_output=True, text=True, check=True, timeout=20)
    assert probe.stdout.strip() == "Bundled"


def test_stage_embeds_only_verified_media_binary_pair_with_notices(tmp_path):
    executable = tmp_path / "built"
    executable.write_bytes(b"fixture executable")
    icon = Path(__file__).resolve().parents[1] / "resources" / "AppIcon.icns"
    media = tmp_path / "media"
    (media / "bin").mkdir(parents=True)
    (media / "licenses" / "media").mkdir(parents=True)
    (media / "licenses" / "media" / "notice.txt").write_text("fixture notice")
    manifest = {"schema": 1, "binaries": {}}
    for name in ("ffmpeg", "ffprobe", "aria2c"):
        payload = name.encode()
        (media / "bin" / name).write_bytes(payload)
        manifest["binaries"][name] = {"sha256": hashlib.sha256(payload).hexdigest()}
    (media / "media-build.json").write_text(json.dumps(manifest))
    app = stage(executable, icon, tmp_path, media_stage=media)
    assert {p.name for p in (app / "Contents" / "MacOS").iterdir()} == {"MediaGrabber", "ffmpeg", "ffprobe"}
    assert (app / "Contents" / "MacOS" / "ffmpeg").stat().st_mode & stat.S_IXUSR
    assert (app / "Contents" / "Resources" / "licenses" / "media" / "notice.txt").read_text() == "fixture notice"
    embedded = stage(executable, icon, tmp_path, media_stage=media, media_in_worker=True)
    embedded_contents = embedded / "Contents"
    assert {p.name for p in (embedded_contents / "MacOS").iterdir()} == {"MediaGrabber"}
    assert (embedded_contents / "Resources" / "media-build.json").is_file()
    metadata = plistlib.loads((embedded_contents / "Info.plist").read_bytes())
    assert metadata["LSMinimumSystemVersion"] == "15.0"
    assert metadata["MediaGrabberMediaPackaging"] == "embedded-worker"
    assert plistlib.loads((app / "Contents" / "Info.plist").read_bytes())["MediaGrabberMediaPackaging"] == "adjacent-tools"
    (media / "bin" / "ffprobe").write_bytes(b"replacement")
    with pytest.raises(ValueError, match="does not match"):
        stage(executable, icon, tmp_path, media_stage=media)
    assert len(list(tmp_path.glob("native-preview-*"))) == 2


def test_stage_preserves_original_icon_and_never_overwrites_an_existing_bundle(tmp_path):
    executable = tmp_path / "built"
    executable.write_bytes(b"fixture executable")
    icon = Path(__file__).resolve().parents[1] / "resources" / "AppIcon.icns"
    revision = "0123456789abcdef0123456789abcdef01234567"
    first = stage(executable, icon, tmp_path, source_revision=revision)
    second = stage(executable, icon, tmp_path)
    assert first != second
    assert first.name == second.name == "MediaGrabber.app"
    contents = first / "Contents"
    metadata = plistlib.loads((contents / "Info.plist").read_bytes())
    assert metadata["CFBundleName"] == metadata["CFBundleDisplayName"] == "MediaGrabber"
    assert metadata["CFBundleIdentifier"] == "com.mediagrabber.preview"
    assert metadata["CFBundlePackageType"] == "APPL"
    assert metadata["MediaGrabberSourceRevision"] == revision
    assert metadata["MediaGrabberBuildPurpose"] == "development-preview"
    assert metadata["MediaGrabberMediaPackaging"] == "none"
    assert "MediaGrabberSourceRevision" not in plistlib.loads((second / "Contents" / "Info.plist").read_bytes())
    assert (contents / "Resources" / metadata["CFBundleIconFile"]).read_bytes() == icon.read_bytes()
    binary = contents / "MacOS" / metadata["CFBundleExecutable"]
    assert binary.read_bytes() == executable.read_bytes()
    assert binary.stat().st_mode & stat.S_IXUSR


@pytest.mark.parametrize("bad_input", ["missing", "bad icon", "symlink"])
def test_invalid_inputs_do_not_create_preview_bundles(tmp_path, bad_input):
    executable = tmp_path / "built"
    icon = tmp_path / "AppIcon.icns"
    icon.write_bytes(b"icns fixture")
    if bad_input == "bad icon":
        executable.touch()
        icon.write_bytes(b"impostor")
    if bad_input == "symlink":
        executable.symlink_to(icon)
    with pytest.raises(ValueError):
        stage(executable, icon, tmp_path)
    assert not list(tmp_path.glob("native-preview-*"))


def test_native_preview_archive_preserves_files_and_executable_bits(tmp_path):
    executable = tmp_path / "built"
    executable.write_bytes(b"synthetic app binary")
    icon = Path(__file__).resolve().parents[1] / "resources" / "AppIcon.icns"
    app = stage(executable, icon, tmp_path)
    worker = app / "Contents/MacOS/MediaGrabberWorker"
    worker.write_bytes(b"synthetic signed worker")
    worker.chmod(0o755)
    destination = tmp_path / "archive with spaces"
    destination.mkdir()
    before = fingerprint(app)
    restored = roundtrip(app, destination)
    assert restored != app and restored.name == app.name
    assert fingerprint(restored) == before == fingerprint(app)
    assert (restored / "Contents/MacOS/MediaGrabberWorker").stat().st_mode & stat.S_IXUSR
    with pytest.raises(ValueError, match="empty archive fixture"):
        roundtrip(app, destination)


def test_native_preview_archive_rejects_symlinks_before_writing(tmp_path):
    app = tmp_path / "MediaGrabber.app"
    app.mkdir()
    source = tmp_path / "outside"
    source.write_text("not bundle content")
    (app / "alias").symlink_to(source)
    destination = tmp_path / "staging"
    destination.mkdir()
    with pytest.raises(ValueError, match="link or special file"):
        roundtrip(app, destination)
    assert not list(destination.iterdir())
    assert source.read_text() == "not bundle content"
