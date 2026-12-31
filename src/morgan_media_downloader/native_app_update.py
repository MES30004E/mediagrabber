"""Update, install and roll back the native app. See docs/APP_UPDATES.md.

The app starts these commands; nothing here runs on a schedule. Installation
happens in a copy of this program kept outside the app, after the app quits.
The old and new apps change places in one atomic step, so the app's location is
never empty, and a journal records enough to finish or explain an interruption.
"""
from __future__ import annotations

import ctypes
from datetime import datetime, timezone
import errno
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time

from .app_archives import _bundle_metadata, _validate_manifest
from .app_installation import (NATIVE, InstallationError, _installation_lock, check_destination, copy_bundle, tree_digest,
                               validate_signature)
from .app_updates import AppUpdateError, AppUpdateManager, _version, download, failure_reason, fetch
from .release_signing import MAX_SIGNATURE_BYTES, SignatureError, app_key, verify as verify_release

JOURNAL = "install.json"
MAX_JOURNAL_BYTES = 16384
WORK_PREFIX = ".mediagrabber-update-"
WORKER = "MediaGrabberWorker"
HELPER = "MediaGrabberUpdater"
# Chrome may keep the old helper open. It has already loaded, so it can finish.
MAY_KEEP_RUNNING = {"MediaGrabberCompanionHost"}
TOKEN = re.compile(r"[0-9a-f]{32}")
QUIT_SECONDS = 120.0
LAUNCH_SECONDS = 60.0


class UpdateFailure(RuntimeError):
    """Carries a fixed reason word. The app turns it into an explanation."""
    def __init__(self, reason):
        super().__init__(reason)
        self.reason = reason


def validate_native_bundle(app: Path):
    validate_signature(app, NATIVE)
    with (app / "Contents/Info.plist").open("rb") as stream: info = plistlib.load(stream)
    worker = app / "Contents/MacOS" / WORKER
    # An app without its worker could never download media or update again.
    if (info.get("MediaGrabberMediaPackaging") != "embedded-worker" or worker.is_symlink()
            or not worker.is_file() or not os.access(worker, os.X_OK)):
        raise InstallationError("The candidate app is incomplete")
    if app_key(app) is None: raise InstallationError("The candidate app could not check its next update")


def bundle_version(app: Path) -> str:
    try:
        with (app / "Contents/Info.plist").open("rb") as stream: version = plistlib.load(stream).get("CFBundleShortVersionString")
        _bundle_metadata(app, version, NATIVE)
        _version(version)
        return version
    except (OSError, ValueError, TypeError, AppUpdateError, plistlib.InvalidFileException):
        raise UpdateFailure("not_mediagrabber") from None


def swap(first: Path, second: Path):
    """Exchange two directories in one step. macOS gives no half-finished state."""
    library = ctypes.CDLL(None, use_errno=True)
    if library.renamex_np(os.fsencode(first), os.fsencode(second), ctypes.c_uint(2)):  # RENAME_SWAP
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def _identity(path: Path):
    try: info = path.lstat()
    except OSError: return None
    return [info.st_dev, info.st_ino] if stat.S_ISDIR(info.st_mode) else None


def _failure_word(error) -> str:
    if isinstance(error, UpdateFailure): return error.reason
    if isinstance(error, AppUpdateError): return error.reason
    if isinstance(error, OSError):
        if error.errno in (errno.EPERM, errno.EACCES, errno.EROFS): return "permission"
        if error.errno in (errno.ENOSPC, errno.EDQUOT): return "disk_full"
    if isinstance(error, InstallationError) and "in progress" in str(error): return "busy"
    if isinstance(error, (InstallationError, ValueError)): return "invalid_app"
    return "failed"


def running_from(target: Path) -> bool:
    """Whether any process still runs from inside the app being replaced."""
    result = subprocess.run(["/bin/ps", "-ww", "-axo", "pid=,comm="], capture_output=True, text=True, timeout=10, check=True)
    prefix = os.path.realpath(target) + "/"
    for record in result.stdout.splitlines():
        parts = record.strip().split(None, 1)
        if len(parts) == 2 and parts[1].startswith("/") and Path(parts[1]).name not in MAY_KEEP_RUNNING:
            if os.path.realpath(parts[1]).startswith(prefix): return True
    return False


def relaunch(target: Path):
    command = ["/usr/bin/open"]
    # Isolated test runs keep their separate home folder in the reopened app.
    if home := os.environ.get("CFFIXED_USER_HOME"): command += ["--env", f"CFFIXED_USER_HOME={home}"]
    subprocess.run([*command, str(target)], capture_output=True, timeout=30, check=True)


class NativeUpdate:
    def __init__(self, root: Path, *, validator=validate_native_bundle, cloner=copy_bundle, exchange=swap,
                 running=running_from, launcher=relaunch, fetcher=fetch, downloader=download,
                 platform_info=None, quit_seconds=QUIT_SECONDS, launch_seconds=LAUNCH_SECONDS, pause=0.25):
        root = Path(root)
        if not root.is_absolute() or root.is_symlink(): raise UpdateFailure("storage")
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.root = root.resolve()
        self.validator, self.cloner, self.exchange = validator, cloner, exchange
        self.running, self.launcher = running, launcher
        self.fetcher, self.downloader = fetcher, downloader
        self.platform_info = platform_info or (lambda: (sys.platform, platform.machine(), platform.mac_ver()[0]))
        self.quit_seconds, self.launch_seconds, self.pause = quit_seconds, launch_seconds, pause

    # Checking and downloading

    def manager(self, app) -> AppUpdateManager:
        app = Path(app)
        return AppUpdateManager(self.root, bundle_version(app), trusted_key=app_key(app), fetcher=self.fetcher, downloader=self.downloader,
                                validator=self.validator,
                                platform_info=self.platform_info, product=NATIVE)

    def check(self, app, cancel) -> dict:
        found = self.manager(app).check_latest(cancel)
        return {"state": "available", "version": found["version"], "size": found["size"]}

    def stage(self, app, cancel, progress) -> dict:
        manager = self.manager(app)
        superseded = manager.describe()["stage_directory"]
        result = manager.stage_latest(cancel, progress)
        self._write("staged.json", {"directory": result["stage_directory"], "version": result["staged_version"]})
        if superseded and superseded != result["stage_directory"]:
            shutil.rmtree(self.root / superseded, ignore_errors=True)
        return {"state": "staged", "version": result["staged_version"]}

    def staged(self, target: Path):
        """The downloaded app, only if it is still exactly what was signed.

        What it must contain comes from the signed manifest each time, checked
        with the installed app's key, never from this updater's own notes.
        """
        directory = self._read("staged.json").get("directory")
        if not isinstance(directory, str) or not re.fullmatch(r"stage-[0-9a-f]{32}", directory):
            raise UpdateFailure("not_downloaded")
        key = app_key(target)
        if key is None: raise UpdateFailure("no_key")
        try:
            raw = self._file(f"{directory}/{NATIVE.manifest_name}", 65536)
            verify_release(raw, self._file(f"{directory}/{NATIVE.signature_name}", MAX_SIGNATURE_BYTES), key)
            manifest = json.loads(raw)
            _validate_manifest(manifest, channel="stable", product=NATIVE)
        except OSError: raise UpdateFailure("not_downloaded") from None
        except SignatureError: raise UpdateFailure("untrusted") from None
        except (ValueError, TypeError): raise UpdateFailure("changed") from None
        version, digest = manifest["version"], manifest["bundle_sha256"]
        app = self.root / directory / "extracted" / "MediaGrabber.app"
        if app.is_symlink() or not app.is_dir() or not app.resolve().is_relative_to(self.root):
            raise UpdateFailure("not_downloaded")
        self._require(app, version, digest)
        return app, version, digest

    def _require(self, app, version, digest):
        if tree_digest(app) != digest or bundle_version(app) != version: raise UpdateFailure("changed")
        self.validator(app)

    # Installing and going back

    def _target(self, target) -> Path:
        target = Path(target)
        if not target.is_absolute() or target.is_symlink() or target.suffix != ".app" or not target.is_dir():
            raise UpdateFailure("not_mediagrabber")
        if "/AppTranslocation/" in str(target): raise UpdateFailure("translocated")
        bundle_version(target)
        if not os.access(target.parent, os.W_OK): raise UpdateFailure("permission")
        return target.resolve()

    def _previous(self, target: Path, record: dict):
        """The app kept by the last installation, only if it is unchanged."""
        previous = record.get("previous")
        if not isinstance(previous, dict) or record.get("target") != str(target): raise UpdateFailure("no_previous")
        app = self._kept_app(previous, target)
        if app is None or not isinstance(previous.get("digest"), str) or not isinstance(previous.get("version"), str):
            raise UpdateFailure("no_previous")
        self._require(app, previous["version"], previous["digest"])
        return app, previous["version"], previous["digest"]

    @staticmethod
    def _kept_app(record, target: Path):
        """Resolve a kept app beside the target, by the exact folder we made."""
        folder = record.get("folder") if isinstance(record, dict) else None
        if not isinstance(folder, str) or not re.fullmatch(re.escape(WORK_PREFIX) + r"[A-Za-z0-9_]{1,32}", folder): return None
        app = target.parent / folder / target.name
        return app if not app.parent.is_symlink() and _identity(app) == record.get("identity") else None

    def _source(self, action, target, record):
        if action == "restore": return self._previous(target, record)
        if action != "install": raise UpdateFailure("failed")
        app, version, digest = self.staged(target)
        if _version(version) <= _version(bundle_version(target)): raise UpdateFailure("current")
        return app, version, digest

    def prepare(self, action, target) -> dict:
        """Find problems while the app is still open, and set up the helper."""
        target = self._target(target)
        _app, version, _digest = self._source(action, target, self._read(JOURNAL))
        try:
            check_destination(target)
            with tempfile.TemporaryDirectory(prefix=WORK_PREFIX, dir=target.parent) as temporary:
                first, second = Path(temporary) / "first", Path(temporary) / "second"
                first.mkdir(); second.mkdir(); (first / "mark").touch()
                self.exchange(first, second)
                if not (second / "mark").exists(): raise OSError("Swap failed")
        except (OSError, InstallationError) as error:
            raise UpdateFailure("permission" if _failure_word(error) == "permission" else "unsupported_volume") from None
        size = sum(path.lstat().st_size for path in _app.rglob("*"))
        if action == "install" and shutil.disk_usage(target.parent).free < size * 2: raise UpdateFailure("disk_full")
        helper = self.root / HELPER
        with tempfile.TemporaryDirectory(prefix=".helper-", dir=self.root) as temporary:
            copy = Path(temporary) / HELPER
            shutil.copyfile(sys.executable, copy); copy.chmod(0o700)
            os.replace(copy, helper)
        return {"state": "ready", "version": version}

    def install(self, action, target, token) -> dict:
        """Run by the helper, outside the app, once the app has been told to quit."""
        if not TOKEN.fullmatch(token): raise UpdateFailure("failed")
        target = self._target(target)
        with _installation_lock(target):
            earlier = self._read(JOURNAL).get("previous")
            journal = {"schema": 1, "token": token, "action": action, "status": "waiting", "target": str(target),
                       "from": bundle_version(target), "to": "", "reason": "",
                       "previous": earlier if self._kept_app(earlier, target) else None}
            self._save(journal)
            deadline = time.monotonic() + self.quit_seconds
            try:
                while self.running(target):
                    if time.monotonic() >= deadline:
                        return self._save(journal, status="failed", reason="still_running")
                    time.sleep(self.pause)
                self._replace(action, target, journal)
            except Exception as error:
                self._save(journal, status="failed", reason=_failure_word(error))
                self._reopen(target)
                return journal
            self._reopen(target)
            return self._confirm(target, journal)

    def _replace(self, action, target, journal):
        source, version, digest = self._source(action, target, journal)
        old, old_version, old_digest = _identity(target), bundle_version(target), tree_digest(target)
        work = candidate = None
        if action == "restore":
            candidate = source
        else:
            work = Path(tempfile.mkdtemp(prefix=WORK_PREFIX, dir=target.parent))
            candidate = work / target.name
        new = None
        try:
            if work is not None: self.cloner(source, candidate)
            self._require(candidate, version, digest)
            new = _identity(candidate)
            if self.running(target): raise UpdateFailure("still_running")
            if _identity(target) != old: raise UpdateFailure("changed")
            superseded = journal["previous"] if action == "install" else None
            self._save(journal, status="replacing", to=version, superseded=superseded,
                       old={"identity": old, "version": old_version, "digest": old_digest},
                       new={"identity": new, "version": version, "digest": digest}, folder=candidate.parent.name)
            self.exchange(candidate, target)
            try:
                if _identity(target) != new or _identity(candidate) != old: raise UpdateFailure("changed")
                self.validator(target)
            except Exception:
                self._swap_back(candidate, target, old=old, new=new)
                raise
        except BaseException:
            # Only ever remove the copy made here, never the user's own app.
            if work is not None and (new is None or _identity(candidate) == new): shutil.rmtree(work, ignore_errors=True)
            raise
        self._mark_installed(journal)

    def _swap_back(self, candidate, target, *, old, new):
        if _identity(target) != new or _identity(candidate) != old: raise UpdateFailure("needs_attention")
        self.exchange(candidate, target)

    def _mark_installed(self, journal):
        self._save(journal, status="installed", reason="",
                   previous={**journal["old"], "folder": journal["folder"]})

    def _reopen(self, target):
        try: self.launcher(target)
        except (OSError, subprocess.SubprocessError): pass  # The app is in place; the user can open it.

    def _confirm(self, target, journal) -> dict:
        """Keep the new app only if it opens. Put the old one back if it can't."""
        deadline = time.monotonic() + self.launch_seconds
        while time.monotonic() < deadline:
            if self._confirmed(journal): return self._finish(target, journal)
            time.sleep(self.pause)
        if self.running(target): return journal  # Slow, but open. Never close it.
        previous = self._kept_app(journal["previous"], target)
        if previous is None: return self._save(journal, reason="needs_attention")
        try:
            self._swap_back(previous, target, old=journal["old"]["identity"], new=journal["new"]["identity"])
        except Exception:
            return self._save(journal, reason="needs_attention")
        kept = None
        if journal["action"] == "restore": kept = {**journal["new"], "folder": journal["folder"]}
        else: shutil.rmtree(previous.parent, ignore_errors=True)  # Now holds the app that would not open.
        superseded = journal.get("superseded")
        self._save(journal, status="rolled_back", reason="did_not_open",
                   previous=kept or (superseded if self._kept_app(superseded, target) else None))
        self._reopen(target)
        return journal

    def _confirmed(self, journal) -> bool:
        try: return stat.S_ISREG((self.root / f"opened-{journal['token']}").lstat().st_mode)
        except OSError: return False

    def _finish(self, target, journal) -> dict:
        superseded = self._kept_app(journal.get("superseded"), target)
        self._save(journal, status="confirmed", superseded=None)
        (self.root / f"opened-{journal['token']}").unlink(missing_ok=True)
        # One previous version is kept. An older one goes only now that a newer
        # version has opened, and only from the folder this updater created.
        if superseded is not None: shutil.rmtree(superseded.parent, ignore_errors=True)
        if journal["action"] == "install":
            directory = self._read("staged.json").get("directory")
            if isinstance(directory, str) and re.fullmatch(r"stage-[0-9a-f]{32}", directory):
                shutil.rmtree(self.root / directory, ignore_errors=True)
            (self.root / "staged.json").unlink(missing_ok=True)
        return journal

    # After an interruption, or when the app wants to know what happened

    @staticmethod
    def _recorded_target(journal) -> Path:
        target = journal.get("target")
        return Path(target) if isinstance(target, str) and target.startswith("/") else Path("/")

    def recover(self) -> dict:
        journal = self._read(JOURNAL)
        target = self._recorded_target(journal)
        if journal.get("status") in ("waiting", "replacing", "installed") and target.suffix == ".app":
            try:
                with _installation_lock(target): self._settle(target, journal)
            except InstallationError as error:
                return {**self.describe(), "state": "in_progress" if _failure_word(error) == "busy" else "needs_attention"}
            except (OSError, KeyError, TypeError): return {**self.describe(), "state": "needs_attention"}
        return self.describe()

    def _settle(self, target, journal):
        """No helper holds the lock, so work out where it stopped."""
        if journal["status"] == "waiting":
            self._save(journal, status="failed", reason="interrupted")
        elif journal["status"] == "installed":
            if self._confirmed(journal): self._finish(target, journal)
        else:
            old, new = journal["old"]["identity"], journal["new"]["identity"]
            here, other = _identity(target), target.parent / journal["folder"] / target.name
            if here == new and _identity(other) == old: self._mark_installed(journal)
            elif here == old:
                self._save(journal, status="failed", reason="interrupted")
                if journal["action"] == "install" and self._kept_app({"folder": journal["folder"], "identity": new}, target):
                    shutil.rmtree(other.parent, ignore_errors=True)
            else: self._save(journal, status="failed", reason="needs_attention")

    def describe(self) -> dict:
        journal = self._read(JOURNAL)
        result = {"state": "idle", "reason": "", "from": "", "to": "", "previous": "", "staged": ""}
        if journal:
            result.update(state=journal.get("status", "idle"), reason=journal.get("reason", ""),
                          **{key: journal.get(key, "") for key in ("from", "to")})
            target = self._recorded_target(journal)
            if self._kept_app(journal.get("previous"), target): result["previous"] = journal["previous"].get("version", "")
        try:
            record = self._read("staged.json")
            if (self.root / record["directory"] / "extracted/MediaGrabber.app").is_dir(): result["staged"] = record["version"]
        except (KeyError, TypeError): pass
        return {key: value if isinstance(value, str) else "" for key, value in result.items()}

    def _file(self, name, limit) -> bytes:
        descriptor = os.open(self.root / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as stream: data = stream.read(limit + 1)
        if len(data) > limit: raise ValueError("Update record is too large")
        return data

    def _read(self, name) -> dict:
        try:
            value = json.loads(self._file(name, MAX_JOURNAL_BYTES))
            return value if isinstance(value, dict) else {}
        except (OSError, ValueError, RecursionError): return {}

    def _write(self, name, value):
        descriptor, temporary = tempfile.mkstemp(prefix=".write-", dir=self.root)
        try:
            with os.fdopen(descriptor, "w") as stream:
                json.dump(value, stream); stream.flush(); os.fsync(stream.fileno())
            os.replace(temporary, self.root / name)
        finally: Path(temporary).unlink(missing_ok=True)

    def _save(self, journal, **changes) -> dict:
        journal.update(changes, updated=datetime.now(timezone.utc).isoformat())
        self._write(JOURNAL, journal)
        return journal


def main(arguments, *, update=NativeUpdate, output=None, owner=0) -> int:
    """`--app-update COMMAND ROOT …`. Prints JSON lines; the last has `state`."""
    output = output or sys.stdout
    cancel = threading.Event()

    def emit(value): print(json.dumps(value), file=output, flush=True)

    last = 0.0

    def progress(event):
        nonlocal last
        total, done = event.get("total"), event.get("downloaded")
        if done is None: emit({"progress": "checking" if "Checking" in event["stage"] else "verifying"})
        elif done == total or time.monotonic() - last > 0.2:
            last = time.monotonic(); emit({"progress": "downloading", "downloaded": done, "total": total})

    def watch_owner():
        # The app holds this pipe open. Closing it, or quitting, cancels.
        try: os.read(owner, 1)
        except OSError: pass
        cancel.set()

    try:
        command, root, *rest = arguments
        if command in ("check", "stage"): threading.Thread(target=watch_owner, daemon=True).start()
        updater = update(Path(root))
        if command == "check": result = updater.check(*rest, cancel)
        elif command == "stage": result = updater.stage(*rest, cancel, progress)
        elif command == "prepare": result = updater.prepare(*rest)
        elif command == "recover": result = updater.recover(*rest)
        elif command == "run":
            try: os.setsid()  # Outlive the app that started this helper.
            except OSError: pass
            result = {"state": updater.install(*rest)["status"]}
        else: raise ValueError(command)
    except Exception as error:
        reason = failure_reason(error) if isinstance(error, (AppUpdateError, InterruptedError)) else _failure_word(error)
        emit({"state": "failed", "reason": reason})
        return 1
    emit(result)
    return 0
