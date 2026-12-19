"""Stage a disposable native preview bundle, never a release or installation."""
from __future__ import annotations

import argparse
import plistlib
from pathlib import Path
import shutil
import tempfile


def stage(executable: Path, icon: Path, destination: Path) -> Path:
    if not executable.is_file() or executable.is_symlink():
        raise ValueError("Expected a built MediaGrabber executable")
    if not icon.is_file() or icon.is_symlink():
        raise ValueError("Expected the original MediaGrabber icon")
    with icon.open("rb") as handle:
        if handle.read(4) != b"icns":
            raise ValueError("Invalid icon header")
    if not destination.is_dir():
        raise ValueError("Expected an existing temporary staging directory")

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
    with (contents / "Info.plist").open("wb") as handle:
        plistlib.dump({
            "CFBundleName": "MediaGrabber",
            "CFBundleDisplayName": "MediaGrabber",
            "CFBundleExecutable": "MediaGrabber",
            "CFBundleIconFile": "AppIcon.icns",
            "CFBundleIdentifier": "com.mediagrabber.preview",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "0.1.0",
            "LSMinimumSystemVersion": "12.0",
            "NSHighResolutionCapable": True,
        }, handle)
    return app


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("icon", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    print(stage(args.executable, args.icon, args.destination))
