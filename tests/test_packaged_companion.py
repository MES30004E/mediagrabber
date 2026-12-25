import json
from pathlib import Path
import plistlib
import shlex
import shutil
import subprocess
import sys

import pytest

from scripts.check_packaged_companion import verify_bundle, verify_native_registration, verify_protocol
from scripts.stage_native_preview import stage


def test_native_registration_probe_exercises_shared_registrar_and_registered_wrapper(tmp_path):
    root = Path(__file__).resolve().parents[1]
    host = tmp_path / "Contents/MacOS/MediaGrabberCompanionHost"
    host.parent.mkdir(parents=True)
    extension = tmp_path / "Contents/Resources/companion"
    extension.mkdir(parents=True)
    # Only the bootloader is simulated; this program runs the real launcher
    # for registration and framing from the wrapper in a disposable home.
    shutil.copytree(root / "companion/chrome", extension / "chrome")
    boot = ("import runpy,sys; sys.frozen=True; sys.executable=sys.argv.pop(1);"
            f"sys.path.insert(0,{str(root / 'src')!r});"
            f"runpy.run_path({str(root / 'native_host_launcher.py')!r}, run_name='__main__')")
    host.write_text(f'#!/bin/sh\nexec {shlex.quote(sys.executable)} -B -I -c {shlex.quote(boot)} "$0" "$@"\n')
    host.chmod(0o700)
    assert verify_native_registration(host) == 5


@pytest.mark.parametrize("changed", ["identity", "extension"])
def test_native_companion_verifier_rejects_wrong_bundle_or_extension_identity(tmp_path, changed, monkeypatch):
    root = Path(__file__).resolve().parents[1]
    app = stage(Path(sys.executable).resolve(), root / "resources/AppIcon.icns", tmp_path,
                companion_host=Path("/bin/sh").resolve(), companion_extension=root / "companion/chrome")
    contents = app / "Contents"
    info = contents / "Info.plist"
    manifest = contents / "Resources/companion/chrome/manifest.json"
    if changed == "identity":
        metadata = plistlib.loads(info.read_bytes())
        metadata["CFBundleExecutable"] = "Other executable"
        info.write_bytes(plistlib.dumps(metadata))
        error = "Unexpected app identity"
    else:
        data = json.loads(manifest.read_text())
        data["key"] = "YWJj"
        manifest.write_text(json.dumps(data))
        error = "extension identity"
        # The hosted job does the actual Mach-O and framing checks; this
        # unit fixture exercises the metadata and asset trust boundary.
        monkeypatch.setattr(subprocess, "run", lambda *args, **kwargs:
                            subprocess.CompletedProcess(args, 0, stdout="Mach-O executable arm64"))
    with pytest.raises(RuntimeError, match=error):
        verify_bundle(app, native_preview=True)


def test_packaging_checker_exercises_actual_host_without_checkout_import_path(tmp_path):
    # Point Python at the source using an explicit command, not PYTHONPATH: the
    # checker deliberately removes environment paths and changes cwd.
    root = Path(__file__).resolve().parents[1]
    command = [sys.executable, "-I", "-c", f"import sys; sys.path.insert(0,{str(root / 'src')!r}); from morgan_media_downloader.youtube_companion.native_host import main; raise SystemExit(main())"]
    assert verify_protocol(command) == 5


@pytest.mark.parametrize("bad", ["wrong_protocol", "extra_bytes", "stderr"])
def test_packaging_checker_rejects_false_success_and_nonprotocol_output(bad):
    payload = json.dumps({"status": "ready", "protocol": 2 if bad == "wrong_protocol" else 1}).encode()
    code = f"import sys,struct; data={payload!r}; sys.stdout.buffer.write(struct.pack('=I',len(data))+data)"
    if bad == "extra_bytes": code += "; sys.stdout.buffer.write(b'noise')"
    if bad == "stderr": code += "; sys.stderr.write('noise')"
    with pytest.raises(RuntimeError): verify_protocol([sys.executable, "-I", "-c", code])
