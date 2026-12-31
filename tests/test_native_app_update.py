"""Native updates with made-up releases and tiny made-up apps. No network."""
import base64
import hashlib
import http.client
import io
import json
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import threading
import urllib.error

from Cryptodome.PublicKey import ECC
from Cryptodome.Signature import eddsa
import pytest

from morgan_media_downloader import native_app_update as native
from morgan_media_downloader import release_signing as signing
from morgan_media_downloader.app_archives import build_development_archive
from morgan_media_downloader.app_installation import FALLBACK, NATIVE
from morgan_media_downloader.app_updates import AppUpdateError, AppUpdateManager
from test_app_archives import COMMIT
import test_app_updates

TOKEN = "a" * 32
# Throwaway keys made for this test run only.
KEY, OTHER_KEY = ECC.generate(curve="ed25519"), ECC.generate(curve="ed25519")
PUBLIC = signing.public_text(KEY)
mac_only = pytest.mark.skipif(sys.platform != "darwin", reason="Uses macOS signing, copying and atomic swapping")


def make_app(folder, version, *, body=b"fixture", key=PUBLIC):
    app = folder / "MediaGrabber.app"
    (app / "Contents/MacOS").mkdir(parents=True)
    for name in ("MediaGrabber", "MediaGrabberWorker"):
        path = app / "Contents/MacOS" / name
        path.write_bytes(struct.pack("<II", 0xFEEDFACF, 0x0100000C) + body + version.encode()); path.chmod(0o755)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": NATIVE.bundle_id, "CFBundleExecutable": "MediaGrabber", "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version, "LSMinimumSystemVersion": "15.0",
        "MediaGrabberMediaPackaging": "embedded-worker", **({signing.UPDATE_KEY: key} if key else {})}))
    return app


def complete(app):
    assert (app / "Contents/MacOS/MediaGrabberWorker").is_file()


def exchange(first, second):
    spare = first.with_name("spare")
    os.rename(first, spare); os.rename(second, first); os.rename(spare, second)


class Releases(test_app_updates.Releases):
    def __init__(self, folder, version="0.2.0"):
        self.version = version
        app = make_app(folder / f"source-{version}", version)
        output = folder / f"release-{version}"
        self.manifest = build_development_archive(app, output, version, COMMIT, validator=complete, product=NATIVE)
        self.archive = (output / self.manifest["asset"]["name"]).read_bytes()
        self.manifest.update(channel="stable", publication_approved=True)
        self.calls = []; self.fail = False; self.cancel_download = False; self.key = KEY
        page = f"https://github.com/MES30004E/mediagrabber/releases/tag/v{version}"
        self.release = {"tag_name": f"v{version}", "draft": False, "prerelease": False, "html_url": page}
        self.sync()

    def sync(self):
        super().sync()
        self.signature = signing.sign(self.manifest_bytes, self.key)
        self.release["assets"][0]["name"] = NATIVE.manifest_name
        self.release["assets"].append({"id": 3, "name": NATIVE.signature_name, "state": "uploaded", "size": len(self.signature),
                                       "digest": "sha256:" + hashlib.sha256(self.signature).hexdigest()})
        for asset in self.release["assets"]:
            asset["browser_download_url"] = (
                f"https://github.com/MES30004E/mediagrabber/releases/download/v{self.version}/{asset['name']}")

    def fetch(self, url, limit):
        if not url.endswith(".sig"): return super().fetch(url, limit)
        self.calls.append(url)
        return self.signature


class Mac:
    """The installed app, its made-up processes, and what gets reopened."""
    def __init__(self, tmp_path, version="0.1.0", **changes):
        self.applications = tmp_path / "Applications"; self.applications.mkdir()
        self.target = make_app(self.applications, version)
        self.root = tmp_path / "updates"
        self.opened = []; self.open_works = True; self.is_running = False
        self.changes = changes

    def update(self, server=None, **changes):
        options = {"validator": complete, "cloner": lambda a, b: shutil.copytree(a, b, symlinks=True),
                   "exchange": exchange, "running": lambda _: self.is_running, "launcher": self.launch,
                   "platform_info": lambda: ("darwin", "arm64", "15.0"),
                   "quit_seconds": 0.05, "launch_seconds": 0.05, "pause": 0.01, **self.changes, **changes}
        if server: options.update(fetcher=server.fetch, downloader=server.download)
        return native.NativeUpdate(self.root, **options)

    def launch(self, target):
        version = self.version()
        self.opened.append(version)
        if self.open_works is True or version in (self.open_works or ()):
            token = json.loads((self.root / "install.json").read_text())["token"]
            (self.root / f"opened-{token}").touch()

    def version(self): return native.bundle_version(self.target)
    def folders(self): return sorted(p for p in self.applications.iterdir() if p.name.startswith(native.WORK_PREFIX))

    def download(self, server):
        assert self.update(server).stage(str(self.target), threading.Event(), lambda _: None)["state"] == "staged"


@pytest.fixture
def mac(tmp_path): return Mac(tmp_path)


def installed(mac, tmp_path, version="0.2.0", token=TOKEN):
    mac.download(Releases(tmp_path, version))
    assert mac.update().prepare("install", str(mac.target)) == {"state": "ready", "version": version}
    return mac.update().install("install", str(mac.target), token)


def test_check_reports_a_newer_version_without_downloading_or_staging(mac, tmp_path):
    server = Releases(tmp_path)
    result = mac.update(server).check(str(mac.target), threading.Event())
    assert result == {"state": "available", "version": "0.2.0", "size": len(server.archive)}
    assert len(server.calls) == 3 and not any(url.endswith(".tar.gz") for url in server.calls)
    assert not list(mac.root.glob("stage-*"))


@pytest.mark.parametrize("error,reason", [
    (urllib.error.HTTPError("u", 404, "", {}, None), "no_release"),
    (urllib.error.HTTPError("u", 429, "", {"Retry-After": "90"}, None), "rate_limited"),
    (urllib.error.HTTPError("u", 500, "", {}, None), "offline"),
    (urllib.error.URLError("private host"), "offline"), (TimeoutError(), "offline"),
    (http.client.IncompleteRead(b""), "offline"), (OSError(28, "No space"), "disk_full"),
    (InterruptedError("stop"), "cancelled"), (json.JSONDecodeError("x", "", 0), "invalid_release")])
def test_check_failures_become_fixed_reasons(mac, error, reason):
    def fetch(*_): raise error
    with pytest.raises(AppUpdateError) as caught:
        mac.update(fetcher=fetch).check(str(mac.target), threading.Event())
    assert caught.value.reason == reason


def test_current_version_and_waiting_period_are_not_reported_as_errors_in_the_release(mac, tmp_path):
    server = Releases(tmp_path)
    newer = make_app(tmp_path / "newer", "0.2.0")
    with pytest.raises(AppUpdateError) as caught: mac.update(server).check(str(newer), threading.Event())
    assert caught.value.reason == "current"

    def limited(*_): raise urllib.error.HTTPError("u", 403, "", {"Retry-After": "90"}, None)
    with pytest.raises(AppUpdateError): mac.update(fetcher=limited).check(str(mac.target), threading.Event())
    with pytest.raises(AppUpdateError) as caught: mac.update(server).check(str(mac.target), threading.Event())
    assert caught.value.reason == "rate_limited" and len(server.calls) == 1


@pytest.mark.parametrize("change,reason", [
    ("other_key", "untrusted"), ("edited", "untrusted"), ("garbage", "untrusted"), ("missing", "no_release"),
    ("no_key", "no_key"), ("no_digest", "invalid_release")])
def test_only_a_release_signed_with_the_apps_own_key_is_considered(mac, tmp_path, change, reason):
    server = Releases(tmp_path)
    if change == "other_key": server.key = OTHER_KEY; server.sync()
    elif change == "edited":
        signature = server.signature; server.manifest["source_commit"] = "2" * 40; server.sync()
        server.signature = signature
        server.release["assets"][2].update(size=len(signature), digest="sha256:" + hashlib.sha256(signature).hexdigest())
    elif change == "garbage":
        server.signature = b"not a signature"
        server.release["assets"][2].update(size=15, digest="sha256:" + hashlib.sha256(server.signature).hexdigest())
    elif change == "missing": del server.release["assets"][2]
    elif change == "no_key": shutil.rmtree(mac.target); make_app(mac.applications, "0.1.0", key=None)
    else: del server.manifest["bundle_sha256"]; server.sync()
    for command in ("check", "stage"):
        arguments = [str(mac.target), threading.Event()] + ([lambda _: None] if command == "stage" else [])
        with pytest.raises(AppUpdateError) as caught: getattr(mac.update(server), command)(*arguments)
        assert caught.value.reason == reason
    assert not any(url.endswith(".tar.gz") for url in server.calls) and not list(mac.root.glob("stage-*"))
    if change == "no_key": assert server.calls == [], "GitHub is not contacted without a key"


def test_signed_archive_must_contain_the_signed_app(mac, tmp_path):
    server = Releases(tmp_path); server.manifest["bundle_sha256"] = "0" * 64; server.sync()
    with pytest.raises(AppUpdateError): mac.download(server)
    assert not list(mac.root.glob("stage-*"))


@pytest.mark.parametrize("change,reason", [("resigned", "untrusted"), ("unsigned", "not_downloaded"), ("app_and_notes", "changed")])
def test_a_download_edited_later_is_refused_using_the_signature(mac, tmp_path, change, reason):
    mac.download(Releases(tmp_path))
    stage, = mac.root.glob("stage-*")
    if change == "resigned":
        (stage / NATIVE.signature_name).write_bytes(signing.sign((stage / NATIVE.manifest_name).read_bytes(), OTHER_KEY))
    elif change == "unsigned": (stage / NATIVE.signature_name).unlink()
    else: (stage / "extracted/MediaGrabber.app/Contents/MacOS/MediaGrabber").write_bytes(b"other")
    with pytest.raises(native.UpdateFailure) as caught: mac.update().prepare("install", str(mac.target))
    assert caught.value.reason == reason


def test_a_signature_for_something_else_is_not_a_release_signature():
    raw = eddsa.new(KEY, "rfc8032").sign(b"{}")
    with pytest.raises(signing.SignatureError): signing.verify(b"{}", base64.b64encode(raw), PUBLIC)
    signing.verify(b"{}", signing.sign(b"{}", KEY), PUBLIC)


def test_neither_app_accepts_the_other_apps_release(mac, tmp_path):
    native_only = Releases(tmp_path / "native")
    fallback = AppUpdateManager(tmp_path / "fallback", "0.1.0", fetcher=native_only.fetch, downloader=native_only.download,
                                validator=complete, platform_info=lambda: ("darwin", "arm64", "15.0"), product=FALLBACK)
    with pytest.raises(AppUpdateError) as caught: fallback.stage_latest(threading.Event(), lambda _: None)
    assert caught.value.reason == "no_release"
    (tmp_path / "python").mkdir()
    fallback_only = test_app_updates.Releases(tmp_path / "python")
    with pytest.raises(AppUpdateError) as caught: mac.update(fallback_only).check(str(mac.target), threading.Event())
    assert caught.value.reason == "no_release"


def test_update_replaces_the_app_reopens_it_and_keeps_the_previous_version(mac, tmp_path):
    result = installed(mac, tmp_path)
    assert result["status"] == "confirmed" and mac.version() == "0.2.0" and mac.opened == ["0.2.0"]
    folder, = mac.folders()
    assert native.bundle_version(folder / "MediaGrabber.app") == "0.1.0"
    described = mac.update().describe()
    assert described == {"state": "confirmed", "reason": "", "from": "0.1.0", "to": "0.2.0",
                         "previous": "0.1.0", "staged": ""}
    assert not list(mac.root.glob("stage-*")) and not list(mac.root.glob("opened-*"))


def test_previous_version_can_be_restored_and_undone(mac, tmp_path):
    installed(mac, tmp_path)
    for expected in ("0.1.0", "0.2.0"):
        assert mac.update().prepare("restore", str(mac.target))["version"] == expected
        assert mac.update().install("restore", str(mac.target), "b" * 32)["status"] == "confirmed"
        assert mac.version() == expected and len(mac.folders()) == 1


def test_only_one_previous_version_is_kept_and_only_after_the_new_one_opens(mac, tmp_path):
    installed(mac, tmp_path)
    mac.open_works = {"0.2.0"}
    failed = installed(mac, tmp_path, "0.3.0", "b" * 32)
    assert failed["status"] == "rolled_back" and mac.version() == "0.2.0"
    assert mac.update().describe()["previous"] == "0.1.0", "A failed update keeps the earlier choice"
    mac.open_works = True
    assert mac.update().install("install", str(mac.target), "c" * 32)["status"] == "confirmed"
    folder, = mac.folders()
    assert mac.version() == "0.3.0" and native.bundle_version(folder / "MediaGrabber.app") == "0.2.0"


def test_app_that_will_not_open_is_replaced_by_the_one_that_did(mac, tmp_path):
    mac.open_works = False
    before = native.tree_digest(mac.target)
    result = installed(mac, tmp_path)
    assert (result["status"], result["reason"]) == ("rolled_back", "did_not_open")
    assert native.tree_digest(mac.target) == before and mac.opened == ["0.2.0", "0.1.0"]
    assert mac.folders() == []


def test_slow_app_that_is_running_is_never_replaced(mac, tmp_path):
    mac.open_works = False
    mac.download(Releases(tmp_path))
    launch = mac.launch

    def slow(target): launch(target); mac.is_running = True
    result = mac.update(launcher=slow).install("install", str(mac.target), TOKEN)
    assert result["status"] == "installed" and mac.version() == "0.2.0"
    (mac.root / f"opened-{TOKEN}").touch()
    assert mac.update().recover()["state"] == "confirmed"


def test_app_that_does_not_quit_is_left_alone(mac, tmp_path):
    mac.download(Releases(tmp_path)); mac.is_running = True
    result = mac.update().install("install", str(mac.target), TOKEN)
    assert (result["status"], result["reason"]) == ("failed", "still_running")
    assert mac.version() == "0.1.0" and mac.opened == [] and mac.folders() == []


@pytest.mark.parametrize("fault,reason", [
    ("changed_download", "changed"), ("bad_copy", "changed"), ("disk_full", "disk_full"),
    ("swap_refused", "permission"), ("invalid_after_swap", "invalid_app"), ("process_list", "failed")])
def test_any_failure_leaves_the_working_app_and_reopens_it(mac, tmp_path, fault, reason):
    mac.download(Releases(tmp_path))
    before = native.tree_digest(mac.target)
    options = {}
    if fault == "changed_download":
        next(mac.root.glob("stage-*/extracted/MediaGrabber.app/Contents/MacOS/MediaGrabber")).write_bytes(b"other")
    elif fault == "bad_copy":
        def partial(source, target):
            shutil.copytree(source, target); (target / "Contents/MacOS/MediaGrabberWorker").write_bytes(b"cut")
        options["cloner"] = partial
    elif fault == "disk_full":
        def full(source, target): target.mkdir(); raise OSError(28, "No space")
        options["cloner"] = full
    elif fault == "swap_refused":
        def refused(*_): raise PermissionError(1, "Operation not permitted")
        options["exchange"] = refused
    elif fault == "invalid_after_swap":
        def invalid(app):
            if app == mac.target.resolve(): raise ValueError("private detail")
        options["validator"] = invalid
    else:
        calls = []
        def broken(_):
            calls.append(1)
            raise subprocess.TimeoutExpired("ps", 10)
        options["running"] = broken
    result = mac.update(**options).install("install", str(mac.target), TOKEN)
    assert (result["status"], result["reason"]) == ("failed", reason)
    assert native.tree_digest(mac.target) == before and mac.opened == ["0.1.0"]
    assert mac.folders() == [], "The unused copy is removed"
    assert mac.update().describe()["state"] == "failed"


class PowerLoss(BaseException):
    pass


@pytest.mark.parametrize("moment,state,version", [
    ("waiting", "failed", "0.1.0"), ("before_swap", "failed", "0.1.0"), ("after_swap", "installed", "0.2.0")])
def test_interruption_is_settled_from_what_is_really_there(mac, tmp_path, moment, state, version):
    mac.download(Releases(tmp_path))
    updater = mac.update()
    if moment == "waiting":
        def lost(_): raise PowerLoss
        updater.running = lost
    else:
        def cut(first, second):
            if moment == "after_swap": exchange(first, second)
            raise PowerLoss
        updater.exchange = cut
    # Power loss runs no cleanup, so keep the folder an exception would remove.
    removed = shutil.rmtree
    native.shutil.rmtree = lambda *a, **k: None
    try:
        with pytest.raises(PowerLoss): updater.install("install", str(mac.target), TOKEN)
    finally: native.shutil.rmtree = removed
    result = mac.update().recover()
    assert result["state"] == state and mac.version() == version
    if state == "failed": assert result["reason"] == "interrupted" and mac.folders() == []
    else: assert result["previous"] == "0.1.0"
    assert mac.update().recover() == result, "Settling twice changes nothing"


def test_recovery_never_touches_an_app_it_does_not_recognise(mac, tmp_path):
    mac.download(Releases(tmp_path))
    updater = mac.update()
    def cut(first, second): exchange(first, second); raise PowerLoss
    updater.exchange = cut
    with pytest.raises(PowerLoss): updater.install("install", str(mac.target), TOKEN)
    folder, = mac.folders()
    shutil.rmtree(mac.target); make_app(mac.applications, "9.9.9")
    result = mac.update().recover()
    assert (result["state"], result["reason"]) == ("failed", "needs_attention")
    assert mac.version() == "9.9.9" and native.bundle_version(folder / "MediaGrabber.app") == "0.1.0"


def test_running_helper_is_reported_as_in_progress(mac, tmp_path):
    installed(mac, tmp_path)
    journal = json.loads((mac.root / "install.json").read_text())
    (mac.root / "install.json").write_text(json.dumps({**journal, "status": "waiting"}))
    with native._installation_lock(mac.target.resolve()):
        assert mac.update().recover()["state"] == "in_progress"


@pytest.mark.parametrize("change,reason", [
    ("nothing_downloaded", "not_downloaded"), ("older", "current"), ("other_app", "not_mediagrabber"),
    ("translocated", "translocated"), ("no_swap", "unsupported_volume"), ("read_only", "permission")])
def test_problems_are_found_before_the_app_quits(mac, tmp_path, change, reason):
    target, options = mac.target, {}
    if change != "nothing_downloaded": mac.download(Releases(tmp_path))
    if change == "older":
        shutil.rmtree(mac.target); make_app(mac.applications, "0.3.0")
    elif change == "other_app":
        path = target / "Contents/Info.plist"; info = plistlib.loads(path.read_bytes())
        path.write_bytes(plistlib.dumps({**info, "CFBundleIdentifier": "com.example.other"}))
    elif change == "translocated":
        (tmp_path / "AppTranslocation").mkdir(); target = make_app(tmp_path / "AppTranslocation", "0.1.0")
    elif change == "no_swap":
        def unsupported(*_): raise OSError(45, "Operation not supported")
        options["exchange"] = unsupported
    elif change == "read_only": mac.applications.chmod(0o500)
    try:
        with pytest.raises(native.UpdateFailure) as caught: mac.update(**options).prepare("install", str(target))
    finally: mac.applications.chmod(0o700)
    assert caught.value.reason == reason and mac.folders() == []


@pytest.mark.parametrize("damage", ["folder", "contents", "journal"])
def test_changed_previous_version_is_never_restored(mac, tmp_path, damage):
    installed(mac, tmp_path)
    folder, = mac.folders(); journal = mac.root / "install.json"
    if damage == "folder": shutil.rmtree(folder)
    elif damage == "contents": (folder / "MediaGrabber.app/Contents/MacOS/MediaGrabber").write_bytes(b"other")
    else:
        record = json.loads(journal.read_text()); record["previous"]["folder"] = "../../elsewhere"
        journal.write_text(json.dumps(record))
    with pytest.raises(native.UpdateFailure) as caught: mac.update().prepare("restore", str(mac.target))
    assert caught.value.reason == ("changed" if damage == "contents" else "no_previous")
    assert mac.version() == "0.2.0"


@pytest.mark.parametrize("content", ["", "[]", "{", '{"status": 4, "target": 7}', '{"status":"replacing","target":"/x.app"}'])
def test_damaged_journal_is_harmless(mac, content):
    mac.root.mkdir(); (mac.root / "install.json").write_text(content)
    before = native.tree_digest(mac.target)
    mac.update().recover()
    assert native.tree_digest(mac.target) == before


def test_command_output_is_bounded_json_without_private_details(mac, tmp_path):
    server = Releases(tmp_path); output = io.StringIO()
    owner, app_end = os.pipe()  # The app keeps its end open while it waits.
    code = native.main(["stage", str(mac.root), str(mac.target)], update=lambda _: mac.update(server), output=output, owner=owner)
    lines = [json.loads(line) for line in output.getvalue().splitlines()]
    assert code == 0 and lines[-1] == {"state": "staged", "version": "0.2.0"}
    assert {"progress": "downloading", "downloaded": len(server.archive), "total": len(server.archive)} in lines

    def fetch(*_): raise RuntimeError("/Users/private token=secret")
    output = io.StringIO()
    code = native.main(["check", str(mac.root), str(mac.target)], update=lambda _: mac.update(fetcher=fetch), output=output, owner=owner)
    os.close(app_end)
    assert code == 1 and json.loads(output.getvalue()) == {"state": "failed", "reason": "invalid_release"}


@mac_only
def test_process_check_sees_the_app_but_not_the_browser_helper_or_similar_names(tmp_path, monkeypatch):
    target = tmp_path / "MediaGrabber.app"
    rows = {"MediaGrabber": True, "MediaGrabberWorker": True, "MediaGrabberCompanionHost": False}
    for name, expected in rows.items():
        out = f" 12 {os.path.realpath(target)}/Contents/MacOS/{name}\n 13 {tmp_path}/MediaGrabber.app.old/Contents/MacOS/MediaGrabber\n"
        monkeypatch.setattr(native.subprocess, "run", lambda *_a, out=out, **_k: subprocess.CompletedProcess([], 0, out, ""))
        assert native.running_from(target) is expected


@mac_only
def test_real_signed_apps_are_copied_checked_swapped_and_noticed_while_running(tmp_path):
    """Real compiler, codesign, ditto, ps and atomic swap, with a tiny app."""
    if not shutil.which("clang"): pytest.skip("No compiler")
    source = tmp_path / "main.c"; source.write_text("#include <unistd.h>\nint main(void){sleep(20);return 0;}\n")
    program = tmp_path / "program"
    subprocess.run(["clang", "-arch", "arm64", "-o", str(program), str(source)], check=True, capture_output=True)

    def sign(app):
        for name in ("MediaGrabberWorker", "MediaGrabber"): shutil.copyfile(program, app / "Contents/MacOS" / name)
        subprocess.run(["codesign", "--force", "--sign", "-", str(app / "Contents/MacOS/MediaGrabberWorker")], check=True, capture_output=True)
        subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True, capture_output=True)
        return app

    mac = Mac(tmp_path)
    sign(mac.target)
    new = sign(make_app(tmp_path / "new", "0.2.0"))
    server = Releases(tmp_path / "server")
    output = tmp_path / "signed-release"
    server.manifest = build_development_archive(new, output, "0.2.0", COMMIT, validator=native.validate_native_bundle, product=NATIVE)
    server.archive = (output / server.manifest["asset"]["name"]).read_bytes()
    server.manifest.update(channel="stable", publication_approved=True); server.sync()

    real = {"validator": native.validate_native_bundle, "cloner": native.copy_bundle, "exchange": native.swap,
            "running": native.running_from}
    mac.changes = real
    mac.download(server)
    mac.update().prepare("install", str(mac.target))
    process = subprocess.Popen([str(mac.target / "Contents/MacOS/MediaGrabber")])
    try:
        assert mac.update().install("install", str(mac.target), TOKEN)["reason"] == "still_running"
        assert mac.version() == "0.1.0"
    finally: process.kill(); process.wait()
    assert mac.update(quit_seconds=5).install("install", str(mac.target), TOKEN)["status"] == "confirmed"
    assert mac.version() == "0.2.0"
    native.validate_native_bundle(mac.target)
    # A re-signed or edited copy no longer matches what was recorded.
    folder, = mac.folders()
    (folder / "MediaGrabber.app/Contents/Info.plist").write_bytes((mac.target / "Contents/Info.plist").read_bytes())
    with pytest.raises(native.UpdateFailure): mac.update().prepare("restore", str(mac.target))
