import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys

import pytest
from PyInstaller.building.utils import format_binaries_and_datas

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from stage_native_preview import stage
from scripts.roundtrip_native_preview import fingerprint, roundtrip


@pytest.mark.parametrize("working_directory", ["swift", "."])
def test_hosted_native_worker_includes_runtime_discoverable_provider(tmp_path, working_directory):
    root = Path(__file__).resolve().parents[1]
    workflow = (root / ".github/workflows/migration-validation.yml").read_text()
    # Resolve the workflow argument from a separate spec directory exactly as
    # PyInstaller's Analysis does, then exercise the real frozen-layout loader.
    worker_commands = re.findall(r"python -m PyInstaller[^\n]*--name MediaGrabberWorker[^\n]*\n(?:[^\n]*\\\n)*[^\n]*", workflow)
    assert len(worker_commands) == 2
    index = 0 if working_directory == "swift" else 1
    command = worker_commands[index]
    (mapping,) = re.findall(r'--add-data ("[^"]+")', command)
    provider_assignment = re.findall(r"^\s*(provider=[^\n]+)$", workflow, re.MULTILINE)[index]
    result = subprocess.run(
        ["bash", "-ec", f'{provider_assignment}\nprintf "%s" {mapping}'],
        cwd=root / working_directory, env={**os.environ, "GITHUB_WORKSPACE": str(root)},
        capture_output=True, text=True, check=True, timeout=10,
    )
    source, destination = result.stdout.split(":", 1)
    spec = tmp_path / "runner temp" / "worker"
    spec.mkdir(parents=True)
    extraction = tmp_path / "extracted"
    for target, file in format_binaries_and_datas([(source, destination)], workingdir=str(spec)):
        output = extraction / target
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_bytes(Path(file).read_bytes())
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
""", str(root / "src")], cwd=extraction, capture_output=True, text=True, check=True, timeout=20)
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
    assert metadata["MediaGrabberReviewedDownloads"] is True
    adjacent_metadata = plistlib.loads((app / "Contents" / "Info.plist").read_bytes())
    assert adjacent_metadata["MediaGrabberMediaPackaging"] == "adjacent-tools"
    assert adjacent_metadata.get("MediaGrabberReviewedDownloads", False) is False
    analysis_only = stage(executable, icon, tmp_path, media_in_worker=True)
    analysis_metadata = plistlib.loads((analysis_only / "Contents" / "Info.plist").read_bytes())
    assert analysis_metadata["MediaGrabberMediaPackaging"] == "none"
    assert analysis_metadata.get("MediaGrabberReviewedDownloads", False) is False
    (media / "bin" / "ffprobe").write_bytes(b"replacement")
    with pytest.raises(ValueError, match="does not match"):
        stage(executable, icon, tmp_path, media_stage=media)
    assert len(list(tmp_path.glob("native-preview-*"))) == 3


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


@pytest.mark.parametrize(("packaging", "capability", "worker_mode"), [
    ("none", True, 0o755),
    ("adjacent-tools", True, 0o755),
    ("embedded-worker", None, 0o755),
    ("embedded-worker", 1, 0o755),
    ("embedded-worker", True, None),
    ("embedded-worker", True, 0o644),
    ("embedded-worker", True, 0o755),
])
def test_native_preview_archive_requires_consistent_download_capability(
    tmp_path, packaging, capability, worker_mode,
):
    executable = tmp_path / "built"
    executable.write_bytes(b"synthetic app binary")
    icon = Path(__file__).resolve().parents[1] / "resources/AppIcon.icns"
    app = stage(executable, icon, tmp_path)
    contents = app / "Contents"
    plist = contents / "Info.plist"
    metadata = plistlib.loads(plist.read_bytes())
    metadata["MediaGrabberMediaPackaging"] = packaging
    if capability is not None:
        metadata["MediaGrabberReviewedDownloads"] = capability
    plist.write_bytes(plistlib.dumps(metadata))
    worker = contents / "MacOS/MediaGrabberWorker"
    if worker_mode is not None:
        worker.write_bytes(b"synthetic worker")
        worker.chmod(worker_mode)
    destination = tmp_path / "archive"
    destination.mkdir()

    if packaging == "embedded-worker" and capability is True and worker_mode == 0o755:
        restored = roundtrip(app, destination)
        saved = plistlib.loads((restored / "Contents/Info.plist").read_bytes())
        assert saved["MediaGrabberReviewedDownloads"] is True
        assert (restored / "Contents/MacOS/MediaGrabberWorker").stat().st_mode & stat.S_IXUSR
    else:
        with pytest.raises(ValueError, match="Native preview Download capability"):
            roundtrip(app, destination)
        assert not list(destination.iterdir())


@pytest.mark.parametrize("changed", ["display-name", "bundle-name", "icon-bytes"])
def test_native_preview_archive_rejects_misbranded_final_bundle(tmp_path, changed):
    executable = tmp_path / "built"
    executable.write_bytes(b"synthetic app binary")
    original_icon = Path(__file__).resolve().parents[1] / "resources/AppIcon.icns"
    app = stage(executable, original_icon, tmp_path)
    contents = app / "Contents"
    if changed == "icon-bytes":
        (contents / "Resources/AppIcon.icns").write_bytes(b"icns not the original icon")
    else:
        plist = contents / "Info.plist"
        metadata = plistlib.loads(plist.read_bytes())
        key = "CFBundleDisplayName" if changed == "display-name" else "CFBundleName"
        metadata[key] = "Legacy Downloader"
        plist.write_bytes(plistlib.dumps(metadata))
    destination = tmp_path / "archive"
    destination.mkdir()
    with pytest.raises(ValueError, match="Native preview branding"):
        roundtrip(app, destination)
    assert not list(destination.iterdir())


def test_provider_license_from_pinned_checkout_survives_preview_archive(tmp_path):
    root = Path(__file__).resolve().parents[1]
    executable = tmp_path / "built"
    executable.write_bytes(b"synthetic app binary")
    license_file = root / "bgutil-ytdlp-pot-provider" / "LICENSE"
    result = subprocess.run([
        sys.executable, str(root / "scripts/stage_native_preview.py"), str(executable),
        str(root / "resources/AppIcon.icns"), str(tmp_path), "--provider-license", str(license_file),
    ], capture_output=True, text=True, timeout=20)
    assert result.returncode == 0, result.stderr
    archive_stage = tmp_path / "archive stage"
    archive_stage.mkdir()
    restored = roundtrip(Path(result.stdout.strip()), archive_stage)
    assert (restored / "Contents/Resources/licenses/bgutil-ytdlp-pot-provider/LICENSE").read_bytes() == license_file.read_bytes()


@pytest.mark.parametrize("invalid", [None, "missing asset", "linked asset", "nonexecutable host"])
def test_native_preview_stages_exact_companion_files_and_executable_host(tmp_path, invalid):
    root = Path(__file__).resolve().parents[1]
    binary = tmp_path / "built"
    binary.write_bytes(b"Synthetic Swift app")
    host = tmp_path / "built-host"
    host.write_bytes(b"Synthetic Companion host")
    host.chmod(0o644 if invalid == "nonexecutable host" else 0o700)
    extension = tmp_path / "extension"
    extension.mkdir()
    names = {"manifest.json", "core.mjs", "popup.js", "popup.html", "popup.css"}
    for name in names:
        source = root / "companion/chrome" / name
        target = extension / name
        if name == "popup.js" and invalid == "missing asset":
            continue
        if name == "popup.js" and invalid == "linked asset":
            target.symlink_to(source)
        else:
            target.write_bytes(source.read_bytes())
    (extension / "local-export.txt").write_text("Synthetic non-distributable file")
    result = subprocess.run([
        sys.executable, str(root / "scripts/stage_native_preview.py"), str(binary),
        str(root / "resources/AppIcon.icns"), str(tmp_path),
        "--companion-host", str(host), "--companion-extension", str(extension),
    ], capture_output=True, text=True, timeout=20)
    if invalid:
        assert result.returncode != 0
        assert "Expected a complete native Companion payload" in result.stderr
        assert not list(tmp_path.glob("native-preview-*"))
        return
    assert result.returncode == 0, result.stderr
    archive_stage = tmp_path / "companion archive"
    archive_stage.mkdir()
    contents = roundtrip(Path(result.stdout.strip()), archive_stage) / "Contents"
    shipped = contents / "Resources/companion/chrome"
    assert {entry.name for entry in shipped.iterdir()} == names
    assert all((shipped / name).read_bytes() == (extension / name).read_bytes() for name in names)
    installed_host = contents / "MacOS/MediaGrabberCompanionHost"
    assert installed_host.read_bytes() == host.read_bytes()
    assert installed_host.stat().st_mode & stat.S_IXUSR


@pytest.mark.parametrize("bad_license", ["missing", "symlink", "empty"])
def test_invalid_provider_license_fails_before_creating_bundle(tmp_path, bad_license):
    root = Path(__file__).resolve().parents[1]
    executable = tmp_path / "built"
    executable.touch()
    license_file = tmp_path / "LICENSE"
    if bad_license == "symlink":
        license_file.symlink_to(root / "bgutil-ytdlp-pot-provider" / "LICENSE")
    elif bad_license == "empty":
        license_file.touch()
    result = subprocess.run([
        sys.executable, str(root / "scripts/stage_native_preview.py"), str(executable),
        str(root / "resources/AppIcon.icns"), str(tmp_path), "--provider-license", str(license_file),
    ], capture_output=True, text=True, timeout=20)
    assert result.returncode != 0
    assert "Expected the pinned provider license" in result.stderr
    assert not list(tmp_path.glob("native-preview-*"))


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
