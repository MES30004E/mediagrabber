"""Round-trip a disposable native preview before hosted signature/launch checks."""
from __future__ import annotations

import argparse
import hashlib
from pathlib import Path, PurePosixPath
import plistlib
import stat
import tarfile


APP_NAME = "MediaGrabber.app"
ORIGINAL_ICON = Path(__file__).resolve().parents[1] / "resources/AppIcon.icns"
MAX_ENTRIES = 10_000
MAX_BYTES = 1_000_000_000


def fingerprint(app: Path):
    entries = {}
    total = 0
    for path in app.rglob("*"):
        mode = path.lstat().st_mode
        if stat.S_ISDIR(mode):
            value = ("directory",)
        elif stat.S_ISREG(mode):
            with path.open("rb") as stream:
                total += path.stat().st_size
                if total > MAX_BYTES:
                    raise ValueError("Native preview exceeds archive size limit")
                value = ("file", mode & 0o111, hashlib.file_digest(stream, "sha256").hexdigest())
        else:
            raise ValueError("Native preview contains a link or special file")
        entries[path.relative_to(app).as_posix()] = value
        if len(entries) > MAX_ENTRIES:
            raise ValueError("Native preview exceeds archive entry limit")
    return entries


def verify_branding(app: Path, entries: dict) -> dict:
    contents = app / "Contents"
    try:
        plist = contents / "Info.plist"
        if entries.get("Contents/Info.plist", (None,))[0] != "file" or plist.stat().st_size > 64_000:
            raise ValueError("Expected a bounded Info.plist")
        with plist.open("rb") as stream:
            metadata = plistlib.load(stream)
        expected = {
            "CFBundleName": "MediaGrabber",
            "CFBundleDisplayName": "MediaGrabber",
            "CFBundleExecutable": "MediaGrabber",
            "CFBundleIconFile": "AppIcon.icns",
        }
        if not isinstance(metadata, dict) or any(metadata.get(key) != value for key, value in expected.items()):
            raise ValueError("Unexpected name, executable or icon reference")
        icon = entries.get("Contents/Resources/AppIcon.icns", ())
        with ORIGINAL_ICON.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        if len(icon) != 3 or icon[0] != "file" or icon[2] != digest:
            raise ValueError("The bundled icon is not the original icon")
        return metadata
    except (OSError, ValueError, TypeError) as error:
        raise ValueError(f"Native preview branding verification failed: {error}") from error


def verify_download_capability(metadata: dict, entries: dict) -> None:
    packaging = metadata.get("MediaGrabberMediaPackaging")
    enabled = metadata.get("MediaGrabberReviewedDownloads", False)
    if (packaging not in ("none", "adjacent-tools", "embedded-worker")
            or type(enabled) is not bool or enabled != (packaging == "embedded-worker")):
        raise ValueError("Native preview Download capability does not match its media packaging")
    if enabled:
        worker = entries.get("Contents/MacOS/MediaGrabberWorker", ())
        if len(worker) != 3 or worker[0] != "file" or not worker[1] & stat.S_IXUSR:
            raise ValueError("Native preview Download capability requires an executable bundled worker")


def roundtrip(app: Path, destination: Path) -> Path:
    if app.name != APP_NAME or app.is_symlink() or not app.is_dir():
        raise ValueError("Expected a direct native preview bundle")
    if destination.is_symlink() or not destination.is_dir() or any(destination.iterdir()):
        raise ValueError("Expected an empty archive fixture directory")
    if destination.resolve().is_relative_to(app.resolve()):
        raise ValueError("Archive fixture must not be inside the bundle")
    before = fingerprint(app)
    if not before:
        raise ValueError("Native preview is empty")
    verify_download_capability(verify_branding(app, before), before)
    archive_path = destination / "native-preview.tar.gz"
    with tarfile.open(archive_path, "x:gz", dereference=True) as archive:
        archive.add(app, arcname=APP_NAME)
    output = destination / "Extracted Native Preview"
    output.mkdir()
    with tarfile.open(archive_path, "r:gz") as archive:
        members = archive.getmembers()
        names = set()
        total = 0
        for member in members:
            path = PurePosixPath(member.name)
            total += member.size
            if (path.is_absolute() or path.parts[:1] != (APP_NAME,) or ".." in path.parts
                    or path in names or not (member.isdir() or member.isfile())
                    or total > MAX_BYTES or len(names) >= MAX_ENTRIES + 1):
                raise ValueError("Unexpected native preview archive member")
            names.add(path)
        archive.extractall(output, members=members, filter="data")
    restored = output / APP_NAME
    after = fingerprint(restored)
    if after != before or fingerprint(app) != before:
        raise ValueError("Native preview changed during archive round trip")
    verify_download_capability(verify_branding(restored, after), after)
    return restored


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("destination", type=Path)
    options = parser.parse_args()
    print(roundtrip(options.app, options.destination))
