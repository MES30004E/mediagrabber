"""Tokenless stable application update staging; never replaces an installation."""
from __future__ import annotations

import copy
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
import errno
import hashlib
import http.client
import json
import os
from pathlib import Path
import platform
import re
import shutil
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from uuid import uuid4

from .app_archives import APP_NAME, LEGACY_APP_NAME, MAX_ARCHIVE_BYTES, _asset_name, _validate_manifest, extract_release_archive
from .app_installation import FALLBACK, NATIVE, validate_signature
from .logging_setup import redact_secrets
from .release_signing import MAX_SIGNATURE_BYTES, SignatureError, verify as verify_release

API = "https://api.github.com/repos/MES30004E/mediagrabber/releases/latest"
REPOSITORY = "https://github.com/MES30004E/mediagrabber"
HEADERS = {"User-Agent": "MediaGrabber/0.1", "Accept": "application/vnd.github+json",
           "X-GitHub-Api-Version": "2026-03-10"}


# Names this updater may request, for either product.
RELEASE_FILES = {FALLBACK.manifest_name, NATIVE.manifest_name, NATIVE.signature_name}


class AppUpdateError(RuntimeError):
    def __init__(self, message, reason="invalid_release"):
        super().__init__(message)
        self.reason = reason


def failure_reason(error) -> str:
    """A fixed word for the app to explain; never the error's own text."""
    if isinstance(error, AppUpdateError): return error.reason
    if isinstance(error, InterruptedError): return "cancelled"
    if isinstance(error, urllib.error.HTTPError):
        return {403: "rate_limited", 404: "no_release", 429: "rate_limited"}.get(error.code, "offline")
    if isinstance(error, (urllib.error.URLError, http.client.HTTPException, TimeoutError, ConnectionError)): return "offline"
    if isinstance(error, OSError): return "disk_full" if error.errno in (errno.ENOSPC, errno.EDQUOT) else "storage"
    return "invalid_release"


def _version(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}", value):
        raise AppUpdateError("Unsupported application version")
    return tuple(map(int, value.split(".")))


def _cancelled(cancel):
    if cancel.is_set(): raise InterruptedError("App update staging cancelled; nothing installed")


class _SafeRedirect(urllib.request.HTTPRedirectHandler):
    def __init__(self, source):
        super().__init__()
        self.source = source

    def redirect_request(self, request, fp, code, message, headers, newurl):
        if self.source == API:
            raise AppUpdateError("Authoritative app release metadata must not redirect")
        parsed = urllib.parse.urlsplit(newurl)
        if (parsed.scheme != "https" or parsed.hostname not in {"github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"}
                or parsed.username or parsed.password or parsed.port not in (None, 443)
                or (parsed.hostname == "github.com" and newurl != self.source)):
            raise AppUpdateError("App release download redirected to an unapproved source")
        return super().redirect_request(request, fp, code, message, headers, newurl)


def _open(url):
    if url != API:
        match = re.fullmatch(re.escape(REPOSITORY) + r"/releases/download/v([0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4})/([^/]+)", url)
        if not match or match[2] not in {*RELEASE_FILES, _asset_name(match[1]), _asset_name(match[1], legacy=True),
                                         _asset_name(match[1], product=NATIVE)}:
            raise AppUpdateError("Unapproved app release source")
    return urllib.request.build_opener(_SafeRedirect(url)).open(urllib.request.Request(url, headers=HEADERS), timeout=15)


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result: raise AppUpdateError("Duplicate app release JSON member")
        result[key] = value
    return result


def fetch(url, limit):
    with _open(url) as response: data = response.read(limit + 1)
    if len(data) > limit: raise AppUpdateError("App release response exceeds size limit")
    return data


def download(url, destination, expected_size, cancel, progress):
    total = 0
    with _open(url) as response, destination.open("xb") as output:
        while True:
            _cancelled(cancel)
            chunk = response.read(262144)
            if not chunk: break
            total += len(chunk)
            if total > expected_size: raise AppUpdateError("App archive exceeds its declared size")
            output.write(chunk)
            progress({"stage": "Downloading", "downloaded": total, "total": expected_size})
        output.flush(); os.fsync(output.fileno())
    if total != expected_size: raise AppUpdateError("App archive download is incomplete")


class AppUpdateManager:
    def __init__(self, root, installed_version, *, fetcher=fetch, downloader=download, validator=validate_signature, platform_info=None, product=FALLBACK,
                 trusted_key=None):
        self.root = Path(root).absolute(); self.installed_version = installed_version
        self.product, self.trusted_key = product, trusted_key
        self.fetcher, self.downloader, self.validator = fetcher, downloader, validator
        self.platform_info = platform_info or (lambda: (sys.platform, platform.machine(), platform.mac_ver()[0]))
        self._operation_lock = threading.Lock(); self._state_lock = threading.RLock()
        self._state = {"status": "No app update staged; current installation unchanged", "staged_version": "",
                       "stage_directory": "", "last_stage": "", "last_error": "", "retry_until": 0}
        self._load()

    def _load(self):
        try:
            if self.root.is_symlink() or (self.root / "state.json").is_symlink(): return
            with (self.root / "state.json").open("rb") as stream: data = stream.read(16385)
            if len(data) > 16384: return
            record = json.loads(data)
            if not isinstance(record, dict): return
            for key in ("staged_version", "last_stage", "last_error"):
                if isinstance(record.get(key), str): self._state[key] = redact_secrets(record[key])[:500]
            stage = record.get("stage_directory")
            if isinstance(stage, str) and re.fullmatch(r"stage-[0-9a-f]{32}", stage): self._state["stage_directory"] = stage
            deadline = record.get("retry_until")
            if type(deadline) in (int, float) and 0 <= deadline <= time.time() + 604800:
                self._state["retry_until"] = deadline
            if self._state["stage_directory"]:
                self._state["status"] = "Previously staged; revalidation required before installation; not installed"
        except (OSError, ValueError, TypeError, RecursionError): pass

    def _save(self, record=None):
        if self.root.is_symlink(): raise AppUpdateError("App staging directory must not be a symlink")
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True); self.root.chmod(0o700)
        fd, name = tempfile.mkstemp(prefix=".state-", dir=self.root)
        try:
            with os.fdopen(fd, "w") as stream:
                json.dump(self._state if record is None else record, stream); stream.flush(); os.fsync(stream.fileno())
            os.replace(name, self.root / "state.json")
        finally: Path(name).unlink(missing_ok=True)

    def describe(self):
        with self._state_lock:
            result = copy.deepcopy(self._state)
        result["staged_path"] = ""
        if result["stage_directory"]:
            stage = self.root / result["stage_directory"] / "extracted"
            candidates = [path for name in (APP_NAME, LEGACY_APP_NAME)
                          if (path := stage / name).exists() or path.is_symlink()]
            if (len(candidates) == 1 and (app := candidates[0]).is_dir() and not app.is_symlink()
                    and app.resolve().is_relative_to(self.root.resolve())):
                result["staged_path"] = str(app)
            else:
                result["staged_version"] = ""
                result["status"] = "Staged candidate unavailable; stage again. Nothing installed"
        return result

    @staticmethod
    def _asset(release, name, version, maximum):
        assets = release.get("assets")
        if not isinstance(assets, list) or len(assets) > 200: raise AppUpdateError("Invalid release assets")
        matches = [entry for entry in assets if isinstance(entry, dict) and entry.get("name") == name]
        if len(matches) != 1:
            # A release for the other product simply has nothing for this one.
            raise AppUpdateError("Required app release asset missing or duplicated", "invalid_release" if matches else "no_release")
        asset = matches[0]
        if (asset.get("state") != "uploaded" or asset.get("browser_download_url") != f"{REPOSITORY}/releases/download/v{version}/{name}" or
                type(asset.get("size")) is not int or not 0 < asset["size"] <= maximum or
                not isinstance(asset.get("digest"), str) or not re.fullmatch(r"sha256:[0-9a-f]{64}", asset["digest"])):
            raise AppUpdateError("Release asset source, size or SHA-256 digest is invalid")
        return asset

    def _json(self, url, limit):
        data = self.fetcher(url, limit)
        if not isinstance(data, bytes) or len(data) > limit: raise AppUpdateError("App metadata response exceeds limit")
        return json.loads(data, object_pairs_hook=_unique_object), data

    def _bytes(self, asset, limit):
        data = self.fetcher(asset["browser_download_url"], limit)
        if not isinstance(data, bytes) or len(data) > limit: raise AppUpdateError("App metadata response exceeds limit")
        if len(data) != asset["size"] or "sha256:" + hashlib.sha256(data).hexdigest() != asset["digest"]:
            raise AppUpdateError("App release manifest integrity check failed")
        return data

    def _latest(self, cancel, progress):
        """Read and check release metadata only. Nothing is written or downloaded."""
        with self._state_lock:
            if time.time() < self._state["retry_until"]: raise AppUpdateError("App update rate limited; retry later", "rate_limited")
        _cancelled(cancel)
        system, architecture, os_version = self.platform_info()
        if system != "darwin" or architecture != "arm64": raise AppUpdateError("App updates require Apple Silicon macOS", "incompatible")
        if self.product.signature_name and not self.trusted_key:
            raise AppUpdateError("This build has no key to check a release with", "no_key")
        progress({"stage": "Checking stable app release"})
        release, _ = self._json(API, 2_097_152)
        if not isinstance(release, dict) or release.get("draft") is not False or release.get("prerelease") is not False:
            raise AppUpdateError("No supported stable app release confirmed")
        tag = release.get("tag_name")
        if not isinstance(tag, str) or not tag.startswith("v"): raise AppUpdateError("Invalid app release tag")
        version = tag[1:]
        if _version(version) <= _version(self.installed_version): raise AppUpdateError("No newer stable app release", "current")
        if release.get("html_url") != f"{REPOSITORY}/releases/tag/{tag}": raise AppUpdateError("Unexpected app release repository")
        manifest_asset = self._asset(release, self.product.manifest_name, version, 65536)
        _cancelled(cancel)
        raw = self._bytes(manifest_asset, 65536)
        signature = b""
        if self.product.signature_name:
            # Nothing in the manifest is read until its signature is accepted.
            signature = self._bytes(self._asset(release, self.product.signature_name, version, MAX_SIGNATURE_BYTES), MAX_SIGNATURE_BYTES)
            try: verify_release(raw, signature, self.trusted_key)
            except SignatureError: raise AppUpdateError("App release is not signed by the expected publisher", "untrusted") from None
        manifest = json.loads(raw, object_pairs_hook=_unique_object)
        asset = _validate_manifest(manifest, channel="stable", product=self.product)
        binary_asset = self._asset(release, asset["name"], version, MAX_ARCHIVE_BYTES)
        if manifest["version"] != version or asset["size"] != binary_asset["size"] or "sha256:" + asset["sha256"] != binary_asset["digest"]:
            raise AppUpdateError("App release manifest does not match its release assets")
        minimum = manifest.get("minimum_macos")
        if not isinstance(minimum, str) or not re.fullmatch(r"[0-9]{1,3}\.[0-9]{1,3}", minimum): raise AppUpdateError("Invalid minimum macOS version")
        if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", os_version or "") or tuple(map(int, os_version.split("."))) < tuple(map(int, minimum.split("."))):
            raise AppUpdateError("App release is incompatible with this macOS version", "incompatible")
        _cancelled(cancel)
        return version, manifest, (raw, signature), asset, binary_asset

    def check_latest(self, cancel) -> dict:
        """Report a newer compatible release without downloading or staging it."""
        try: version, _manifest, _files, asset, _binary = self._latest(cancel, lambda _event: None)
        except Exception as error:
            self._remember_rate_limit(error)
            with self._state_lock:
                if isinstance(error, urllib.error.HTTPError): self._save()
            raise AppUpdateError(redact_secrets(str(error))[:500] or type(error).__name__, failure_reason(error)) from None
        return {"version": version, "size": asset["size"]}

    def _remember_rate_limit(self, error):
        if not isinstance(error, urllib.error.HTTPError) or error.code not in (403, 429): return
        delay = 60
        try: delay = max(delay, float((error.headers or {}).get("Retry-After", 0)))
        except (ValueError, TypeError):
            try: delay = max(delay, parsedate_to_datetime(error.headers["Retry-After"]).timestamp() - time.time())
            except (KeyError, ValueError, TypeError): pass
        if (error.headers or {}).get("X-RateLimit-Remaining") == "0":
            try: delay = max(delay, float(error.headers["X-RateLimit-Reset"]) - time.time())
            except (KeyError, ValueError, TypeError): pass
        with self._state_lock: self._state["retry_until"] = time.time() + min(delay, 604800)

    def stage_latest(self, cancel, progress):
        if not self._operation_lock.acquire(blocking=False): raise AppUpdateError("App update staging already in progress", "busy")
        pending = None
        try:
            version, manifest, (raw, signature), asset, binary_asset = self._latest(cancel, progress)
            with self._state_lock: self._save()
            with tempfile.TemporaryDirectory(prefix=".stage-", dir=self.root) as temporary:
                stage = Path(temporary); archive = stage / asset["name"]
                self.downloader(binary_asset["browser_download_url"], archive, asset["size"], cancel, progress)
                _cancelled(cancel)
                progress({"stage": "Verifying archive and staged application"})
                extract_release_archive(archive, manifest, stage / "extracted", validator=self.validator, product=self.product)
                _cancelled(cancel)
                (stage / self.product.manifest_name).write_bytes(raw)
                if self.product.signature_name: (stage / self.product.signature_name).write_bytes(signature)
                destination = self.root / ("stage-" + uuid4().hex)
                stage.rename(destination)
                pending = destination
                with self._state_lock:
                    record = dict(self._state, stage_directory=destination.name, staged_version=version,
                        last_stage=datetime.now(timezone.utc).isoformat(), last_error="",
                        status="Verified candidate staged; not installed. Destination and post-exit replacement remain unresolved")
                    self._save(record)
                    self._state = record
                    pending = None
            return self.describe()
        except Exception as error:
            message = redact_secrets(str(error))[:500] or type(error).__name__
            if pending is not None:
                try: shutil.rmtree(pending)
                except OSError: message += "; uncommitted staging files could not be removed"
            with self._state_lock:
                self._state["last_error"] = "" if isinstance(error, InterruptedError) else message
                self._state["status"] = "Staging cancelled; nothing installed" if isinstance(error, InterruptedError) else "App update staging failed; nothing installed"
                self._remember_rate_limit(error)
                try: self._save()
                except OSError: message += "; staging status could not be saved"
            raise AppUpdateError(message, failure_reason(error)) from None
        finally: self._operation_lock.release()
