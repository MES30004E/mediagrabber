"""Stage a disposable native bundle. This never publishes or installs one."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
from pathlib import Path
import re
import shutil
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from morgan_media_downloader.release_signing import UPDATE_KEY, key_name  # noqa: E402

COMPANION_FILES = ("manifest.json", "core.mjs", "popup.js", "popup.html", "popup.css")
COMPANION_HOST = "MediaGrabberCompanionHost"
VERSION_FILE = Path(__file__).resolve().parents[1] / "swift/VERSION"
PURPOSES = ("development-preview", "release")


def native_version(path: Path = VERSION_FILE) -> str:
    """The native app's only version number. The Python app has its own."""
    version = path.read_text(encoding="ascii").strip()
    if re.fullmatch(r"(0|[1-9][0-9]{0,3})(\.(0|[1-9][0-9]{0,3})){2}", version) is None:
        raise ValueError("swift/VERSION must look like 1.2.3")
    return version


def checked_media_tools(stage: Path) -> list[Path]:
    manifest = json.loads((stage / "media-build.json").read_bytes())
    if manifest.get("schema") != 1:
        raise ValueError("Unexpected media build manifest")
    tools = []
    for name in ("ffmpeg", "ffprobe"):
        path = stage / "bin" / name
        if not path.is_file() or path.is_symlink():
            raise ValueError(f"Expected staged {name}")
        hasher = hashlib.sha256()
        with path.open("rb") as source:
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                hasher.update(chunk)
        if hasher.hexdigest() != manifest.get("binaries", {}).get(name, {}).get("sha256"):
            raise ValueError(f"Staged {name} does not match the build manifest")
        tools.append(path)
    if not (stage / "licenses" / "media").is_dir():
        raise ValueError("Missing media tool notices")
    return tools


def stage(executable: Path, icon: Path, destination: Path, *, media_stage: Path | None = None,
          media_in_worker: bool = False, source_revision: str | None = None,
          provider_license: Path | None = None, companion_host: Path | None = None,
          companion_extension: Path | None = None, purpose: str = PURPOSES[0],
          update_key: str | None = None) -> Path:
    version = native_version()
    if purpose not in PURPOSES:
        raise ValueError("Unknown build purpose")
    if update_key is not None:
        key_name(update_key)  # Raises for anything but a usable public key.
    if source_revision is not None and re.fullmatch(r"[0-9a-f]{40}", source_revision) is None:
        raise ValueError("Expected a full lowercase source revision")
    if not executable.is_file() or executable.is_symlink():
        raise ValueError("Expected a built MediaGrabber executable")
    if not icon.is_file() or icon.is_symlink():
        raise ValueError("Expected the original MediaGrabber icon")
    with icon.open("rb") as handle:
        if handle.read(4) != b"icns":
            raise ValueError("Invalid icon header")
    if not destination.is_dir():
        raise ValueError("Expected an existing temporary staging directory")
    tools = checked_media_tools(media_stage) if media_stage is not None else []
    if provider_license is not None and (
        provider_license.is_symlink() or not provider_license.is_file() or provider_license.stat().st_size == 0
    ):
        raise ValueError("Expected the pinned provider license as a nonempty regular file")
    if companion_host is not None or companion_extension is not None:
        if (companion_host is None or companion_extension is None
                or companion_host.is_symlink() or not companion_host.is_file() or not os.access(companion_host, os.X_OK)
                or companion_extension.is_symlink() or not companion_extension.is_dir()
                or any(path.is_symlink() or not path.is_file() or path.stat().st_size == 0
                       for path in (companion_extension / name for name in COMPANION_FILES))):
            raise ValueError("Expected a complete native Companion payload")

    # A unique child guarantees we never overwrite an installed or staged app.
    root = Path(tempfile.mkdtemp(prefix="native-preview-", dir=destination))
    app = root / "MediaGrabber.app"
    contents = app / "Contents"
    binaries, resources = contents / "MacOS", contents / "Resources"
    binaries.mkdir(parents=True)
    resources.mkdir()
    binary = binaries / "MediaGrabber"
    shutil.copyfile(executable, binary)
    binary.chmod(0o755)
    shutil.copyfile(icon, resources / "AppIcon.icns")
    if companion_host is not None and companion_extension is not None:
        host = binaries / COMPANION_HOST
        shutil.copyfile(companion_host, host)
        host.chmod(0o755)
        extension = resources / "companion/chrome"
        extension.mkdir(parents=True)
        for name in COMPANION_FILES:
            shutil.copyfile(companion_extension / name, extension / name)
    if provider_license is not None:
        provider_notices = resources / "licenses" / "bgutil-ytdlp-pot-provider"
        provider_notices.mkdir(parents=True)
        shutil.copyfile(provider_license, provider_notices / "LICENSE")
    if media_stage is not None:
        # The frozen worker already searches its executable's directory.
        for source in ([] if media_in_worker else tools):
            target = binaries / source.name
            shutil.copyfile(source, target)
            target.chmod(0o755)
        shutil.copyfile(media_stage / "media-build.json", resources / "media-build.json")
        shutil.copytree(media_stage / "licenses" / "media", resources / "licenses" / "media")
    with (contents / "Info.plist").open("wb") as handle:
        metadata = {
            "CFBundleName": "MediaGrabber",
            "CFBundleDisplayName": "MediaGrabber",
            "CFBundleExecutable": "MediaGrabber",
            "CFBundleIconFile": "AppIcon.icns",
            "CFBundleIdentifier": "com.mediagrabber.preview",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": version,
            "CFBundleShortVersionString": version,
            "LSMinimumSystemVersion": "15.0" if media_stage is not None else "12.0",
            "NSHighResolutionCapable": True,
            "MediaGrabberBuildPurpose": purpose,
            "MediaGrabberMediaPackaging": ("embedded-worker" if media_in_worker else "adjacent-tools")
            if media_stage is not None else "none",
        }
        if update_key is not None:
            metadata[UPDATE_KEY] = update_key.strip()
        if source_revision is not None:
            metadata["MediaGrabberSourceRevision"] = source_revision
        if media_stage is not None and media_in_worker:
            metadata["MediaGrabberReviewedDownloads"] = True
        plistlib.dump(metadata, handle)
    return app


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("icon", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--media-stage", type=Path)
    parser.add_argument("--media-in-worker", action="store_true")
    parser.add_argument("--source-revision")
    parser.add_argument("--provider-license", type=Path)
    parser.add_argument("--companion-host", type=Path)
    parser.add_argument("--companion-extension", type=Path)
    parser.add_argument("--purpose", choices=PURPOSES, default=PURPOSES[0])
    parser.add_argument("--update-key", type=Path, help="File holding the public key that updates must be signed with")
    args = parser.parse_args()
    print(stage(args.executable, args.icon, args.destination, media_stage=args.media_stage,
                media_in_worker=args.media_in_worker, source_revision=args.source_revision,
                provider_license=args.provider_license, companion_host=args.companion_host,
                companion_extension=args.companion_extension, purpose=args.purpose,
                update_key=args.update_key.read_text(encoding="ascii") if args.update_key else None))
