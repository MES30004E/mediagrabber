"""Update a packaged native app for real, with made-up releases and no network.

Usage: python scripts/check_native_update.py MediaGrabber.app EMPTY_FOLDER

Copies the app into the empty folder, gives it a separate home folder, then
lets its own packaged helper install version 0.2.0, go back, go forward, and
recover from a 0.3.0 that cannot open. The app passed in is never changed.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import threading
import time
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from morgan_media_downloader import native_app_update as native  # noqa: E402
from morgan_media_downloader.app_archives import build_development_archive  # noqa: E402
from morgan_media_downloader.app_installation import NATIVE  # noqa: E402
from morgan_media_downloader.app_updates import API, REPOSITORY  # noqa: E402


def run(*command): return subprocess.run(command, check=True, capture_output=True, text=True).stdout


def versioned(app: Path, folder: Path, version: str, *, broken=False) -> Path:
    folder.mkdir()
    copy = folder / app.name
    run("/usr/bin/ditto", str(app), str(copy))
    path = copy / "Contents/Info.plist"
    info = plistlib.loads(path.read_bytes()); info["CFBundleShortVersionString"] = version
    path.write_bytes(plistlib.dumps(info))
    if broken:
        source = folder / "broken.c"; source.write_text("int main(void){return 1;}\n")
        run("/usr/bin/clang", "-arch", "arm64", "-o", str(copy / "Contents/MacOS/MediaGrabber"), str(source))
    run("/usr/bin/codesign", "--force", "--sign", "-", str(copy))
    return copy


class Release:
    """Answers like GitHub would, from memory."""
    def __init__(self, app, folder, version):
        manifest = build_development_archive(app, folder, version, "1" * 40, validator=native.validate_native_bundle, product=NATIVE)
        self.archive = folder / manifest["asset"]["name"]
        manifest.update(channel="stable", publication_approved=True)
        self.manifest = json.dumps(manifest).encode()
        files = {NATIVE.manifest_name: self.manifest, self.archive.name: self.archive.read_bytes()}
        self.release = json.dumps({
            "tag_name": f"v{version}", "draft": False, "prerelease": False, "html_url": f"{REPOSITORY}/releases/tag/v{version}",
            "assets": [{"name": name, "state": "uploaded", "size": len(data), "digest": "sha256:" + hashlib.sha256(data).hexdigest(),
                        "browser_download_url": f"{REPOSITORY}/releases/download/v{version}/{name}"} for name, data in files.items()]}).encode()

    def fetch(self, url, _limit): return self.release if url == API else self.manifest
    def download(self, _url, destination, _size, _cancel, _progress): shutil.copyfile(self.archive, destination)


class Check:
    def __init__(self, app: Path, folder: Path):
        if not folder.is_dir() or any(folder.iterdir()): raise SystemExit("Use an existing empty folder")
        folder = folder.resolve(); self.folder = folder
        (folder / "Applications").mkdir(); self.home = folder / "home"; self.home.mkdir()
        self.target = folder / "Applications/MediaGrabber.app"
        run("/usr/bin/ditto", str(app), str(self.target))
        self.root = self.home / "Library/Application Support/MediaGrabber/AppUpdates"; self.root.mkdir(parents=True)
        self.environment = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "MEDIAGRABBER_APP_UPDATE": "1",
                            "PYINSTALLER_RESET_ENVIRONMENT": "1", "HOME": str(self.home), "CFFIXED_USER_HOME": str(self.home)}

    def pids(self):
        prefix = str(self.target) + "/"
        rows = (line.split(None, 1) for line in run("/bin/ps", "-ww", "-axo", "pid=,comm=").splitlines())
        return [int(pid) for pid, command in rows if os.path.realpath(command).startswith(prefix)]

    def wait(self, condition, seconds, what):
        deadline = time.monotonic() + seconds
        while not condition():
            if time.monotonic() > deadline: raise SystemExit(f"FAILED: {what}")
            time.sleep(0.2)

    def quit(self):
        for pid in self.pids():
            try: os.kill(pid, signal.SIGTERM)
            except ProcessLookupError: pass
        self.wait(lambda: not self.pids(), 15, "The app did not quit")

    def stage(self, release):
        native.NativeUpdate(self.root, fetcher=release.fetch, downloader=release.download).stage(
            native.bundle_version(self.target), threading.Event(), lambda _event: None)

    def replace(self, action, *, expected, version, seconds=60):
        """What the app does: prepare, start the helper, then quit."""
        before = native._identity(self.target)
        worker = self.target / "Contents/MacOS/MediaGrabberWorker"
        arguments = [str(self.root), action, str(self.target)]
        ready = subprocess.run([str(worker), "--app-update", "prepare", *arguments], env=self.environment,
                               capture_output=True, text=True, stdin=subprocess.DEVNULL)
        if '"ready"' not in ready.stdout: raise SystemExit(f"FAILED: prepare {ready.stdout}")
        helper = subprocess.Popen([str(self.root / native.HELPER), "--app-update", "run", *arguments, uuid4().hex],
                                  env=self.environment, cwd=self.root, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        time.sleep(2)
        if native._identity(self.target) != before: raise SystemExit("FAILED: Replaced while still open")
        started = time.monotonic(); self.quit()
        # The app's location must never be empty, not even for a moment.
        gaps = 0
        while helper.poll() is None:
            gaps += not (self.target / "Contents/Info.plist").exists()
            if time.monotonic() - started > seconds: helper.kill(); raise SystemExit("FAILED: The helper did not finish")
            time.sleep(0.002)
        result = json.loads(helper.stdout.read().splitlines()[-1])["state"]
        self.wait(self.pids, 10, "The app did not reopen")
        actual = native.bundle_version(self.target)
        if (result, actual, gaps) != (expected, version, 0): raise SystemExit(f"FAILED: {action} {result} {actual} gaps={gaps}")
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(self.target))
        print(f"PASSED {action}: {result}, version {actual} open, {time.monotonic() - started:.0f}s after quitting", flush=True)

    def main(self, app):
        first = native.bundle_version(self.target)
        releases = {version: Release(versioned(app, self.folder / f"app-{version}", version, broken=version == "0.3.0"),
                                     self.folder / f"release-{version}", version) for version in ("0.2.0", "0.3.0")}
        os.environ["CFFIXED_USER_HOME"] = str(self.home)
        try:
            native.relaunch(self.target); self.wait(self.pids, 20, "The app did not open")
            self.stage(releases["0.2.0"])
            self.replace("install", expected="confirmed", version="0.2.0")
            self.replace("restore", expected="confirmed", version=first)
            self.replace("restore", expected="confirmed", version="0.2.0")
            self.stage(releases["0.3.0"])
            self.replace("install", expected="rolled_back", version="0.2.0", seconds=150)
            kept = native.NativeUpdate(self.root).describe()["previous"]
            if kept != first: raise SystemExit("FAILED: The earlier version was not kept")
            print("PASSED the earlier version is still kept after the failed update")
        finally:
            self.quit()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("app", type=Path); parser.add_argument("folder", type=Path)
    options = parser.parse_args()
    Check(options.app.resolve(), options.folder).main(options.app.resolve())
