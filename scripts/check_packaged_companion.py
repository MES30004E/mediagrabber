"""Hosted frozen-host qualification only; not full media-app/release qualification."""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import struct
import subprocess
import tempfile
from uuid import UUID

ORIGIN = "chrome-extension://cplbbpknliffempndiphmhaolpgipdgn/"
HOST = "com.morgan.media_downloader.youtube"


def verify_protocol(command: list[str]) -> int:
    packet = b'{"type":"ping"}'
    duplicate = b'{"type":"ping","type":"hello"}'
    cases = [(ORIGIN, struct.pack("=I", len(packet)) + packet, "ready"),
             ("chrome-extension://foreign/", struct.pack("=I", len(packet)) + packet, "rejected"),
             (ORIGIN, struct.pack("=I", 131073), "rejected"),
             (ORIGIN, b"\x01\x00", "rejected"),
             (ORIGIN, struct.pack("=I", len(duplicate)) + duplicate, "rejected")]
    environment = {key: value for key, value in os.environ.items()
                   if key not in {"PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV"} and not key.startswith("_PYI_")}
    environment.update(PATH="/usr/bin:/bin", PYINSTALLER_RESET_ENVIRONMENT="1")
    with tempfile.TemporaryDirectory(prefix="morgan-host-smoke-") as directory:
        for origin, request, expected in cases:
            process = subprocess.run([*command, origin], input=request, capture_output=True,
                                     timeout=30, cwd=directory, env={**environment, "HOME": directory})
            if process.returncode or process.stderr or len(process.stdout) < 4:
                raise RuntimeError("Native host did not return a clean framed response")
            length, = struct.unpack("=I", process.stdout[:4])
            if length > 131072 or len(process.stdout) != length + 4:
                raise RuntimeError("Native host output contains a malformed or extra frame")
            response = json.loads(process.stdout[4:])
            if response.get("status") != expected or (expected == "ready" and response.get("protocol") != 1):
                raise RuntimeError("Native host protocol result did not match the request")
    return len(cases)


def verify_native_registration(helper: Path) -> int:
    with tempfile.TemporaryDirectory(prefix="mediagrabber-registration-") as temporary:
        home = Path(temporary).resolve(strict=True)
        result = subprocess.run([str(helper), "--register-native-companion"], stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=30, cwd=home,
                                env={"HOME": str(home), "PATH": "/usr/bin:/bin", "PYINSTALLER_RESET_ENVIRONMENT": "1"})
        if result.returncode or result.stdout or result.stderr:
            raise RuntimeError("Native Companion did not register cleanly in a disposable home")
        support = home / "Library/Application Support"
        manifest = support / f"Google/Chrome/NativeMessagingHosts/{HOST}.json"
        wrapper = support / "Morgan Media Downloader/companion-host/host"
        expected = {"name": HOST, "type": "stdio", "allowed_origins": [ORIGIN], "path": str(wrapper)}
        data = json.loads(manifest.read_bytes())
        if (any(data.get(key) != value for key, value in expected.items()) or wrapper.is_symlink()
                or not wrapper.is_file() or not os.access(wrapper, os.X_OK)
                or {path.name for path in wrapper.parent.iterdir()} != {"host"} or (home / "Desktop").exists()):
            raise RuntimeError("Unexpected user-level Companion registration")
        def capture(*arguments):
            reply = subprocess.run([str(helper), "--native-capture", *arguments], stdin=subprocess.DEVNULL,
                                   capture_output=True, timeout=30, cwd=home,
                                   env={"HOME": str(home), "PATH": "/usr/bin:/bin", "PYINSTALLER_RESET_ENVIRONMENT": "1"})
            if reply.returncode or reply.stderr or len(reply.stdout) > 256:
                raise RuntimeError("Invalid Companion capture command result")
            return json.loads(reply.stdout)

        started = capture("begin")
        operation = str(UUID(started["operation"]))
        if (started != {"status": "started", "operation": operation}
                or capture("begin") != {"status": "busy", "operation": None}
                or capture("status", operation) != {"status": "waiting", "operation": None}
                or capture("cancel", operation) != {"status": "cancelled", "operation": None}
                or capture("status", operation) != {"status": "expired", "operation": None}):
            raise RuntimeError("Native Companion capture lifecycle did not match the disposable operation")
        return verify_protocol([str(wrapper)])


def verify_bundle(app: Path, *, native_preview: bool = False) -> dict:
    app = app.resolve(strict=True)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    identifier, executable, host = (
        ("com.mediagrabber.preview", "MediaGrabber", "MediaGrabberCompanionHost") if native_preview else
        ("com.morgan.media-downloader", "Morgan Media Downloader", "MorganNativeHost")
    )
    if info.get("CFBundleIdentifier") != identifier or info.get("CFBundleExecutable") != executable:
        raise RuntimeError("Unexpected app identity or GUI entry point")
    if any(info.get(key) != "MediaGrabber" for key in ("CFBundleName", "CFBundleDisplayName")):
        raise RuntimeError("Bundle is missing MediaGrabber display branding")
    helper = app / "Contents/MacOS" / host
    if helper.is_symlink() or not helper.is_file() or not os.access(helper, os.X_OK):
        raise RuntimeError("Packaged native host is missing or not an executable")
    architecture = subprocess.run(["/usr/bin/file", "-b", str(helper)], capture_output=True, text=True, check=True).stdout
    if "Mach-O" not in architecture or "arm64" not in architecture:
        raise RuntimeError("Native host is not an Apple Silicon Mach-O executable")
    extension = app / "Contents/Resources/companion/chrome"
    for name in ("manifest.json", "core.mjs", "popup.js", "popup.html", "popup.css"):
        resource = extension / name
        if (not resource.is_file() or not resource.resolve().is_relative_to(app)
                or (native_preview and (resource.is_symlink() or extension.is_symlink()))):
            raise RuntimeError("Companion asset is missing or escapes the bundle")
    manifest = json.loads((extension / "manifest.json").read_text())
    if manifest.get("name") != "MediaGrabber YouTube Cookie Companion" or manifest.get("action", {}).get("default_title") != "MediaGrabber YouTube Session":
        raise RuntimeError("Unexpected Companion display branding")
    digest = hashlib.sha256(base64.b64decode(manifest["key"], validate=True)).hexdigest()[:32]
    extension_id = "".join(chr(ord("a") + int(char, 16)) for char in digest)
    if ORIGIN != f"chrome-extension://{extension_id}/":
        raise RuntimeError("Shipped extension identity does not match the native host")
    count = verify_native_registration(helper) if native_preview else verify_protocol([str(helper)])
    return {"app_version": info.get("CFBundleShortVersionString"), "extension_version": manifest["version"],
            "native_protocol_cases": count, "scope": "Companion only; not full app/media/release qualification"}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--native-preview", action="store_true")
    arguments = parser.parse_args()
    print(json.dumps(verify_bundle(arguments.app, native_preview=arguments.native_preview), sort_keys=True))
