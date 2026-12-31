"""Release keys, candidates and signing with throwaway keys. Nothing is published."""
import json
import plistlib
from pathlib import Path
import re
import shutil
import sys

from Cryptodome.PublicKey import ECC
import pytest

from morgan_media_downloader import release_signing as signing
from morgan_media_downloader.app_installation import NATIVE
from scripts import native_release as release
from scripts.stage_native_preview import native_version
from test_native_app_update import KEY, OTHER_KEY, PUBLIC, complete, make_app

ROOT = Path(__file__).resolve().parents[1]
REVISION = "1" * 40
PASSPHRASE = "throwaway passphrase"


def project(tmp_path, *, key=PUBLIC):
    root = tmp_path / "project"; (root / "resources").mkdir(parents=True)
    (root / "LICENSE").write_text("fixture")
    if key: (root / "resources/update-public-key.txt").write_text(key + "\n")
    return root


def built(tmp_path, version="0.2.0", **changes):
    app = make_app(tmp_path / "built", version)
    path = app / "Contents/Info.plist"; info = plistlib.loads(path.read_bytes())
    info.update({"MediaGrabberBuildPurpose": "release", "MediaGrabberSourceRevision": REVISION, **changes})
    path.write_bytes(plistlib.dumps({k: v for k, v in info.items() if v is not None}))
    licenses = app / "Contents/Resources/licenses"
    (licenses / "media").mkdir(parents=True); (licenses / "bgutil-ytdlp-pot-provider").mkdir()
    for name in ("NODE_LICENSE", "bgutil-ytdlp-pot-provider/LICENSE", "media/COPYING"): (licenses / name).write_text("fixture")
    (app / "Contents/Resources/media-build.json").write_text(json.dumps({"schema": 1, "sources": {"ffmpeg": {}}}))
    return app


def tagged(_version, _root): return REVISION


def candidate(tmp_path, app=None):
    folder = tmp_path / "candidate"
    release.make_candidate(app or built(tmp_path), folder, validator=complete)
    return folder


def sign(tmp_path, folder, key=KEY, **changes):
    options = {"approve": "0.2.0", "root": tmp_path / "project", "validator": complete, "tag_commit": tagged, **changes}
    return release.sign_release(folder, key, tmp_path / "release", **options)


def test_signed_release_is_accepted_by_the_apps_own_updater(tmp_path):
    project(tmp_path)
    folder = candidate(tmp_path)
    assert json.loads((folder / NATIVE.manifest_name).read_text())["publication_approved"] is False
    result = sign(tmp_path, folder)
    output = tmp_path / "release"
    assert result == {"version": "0.2.0", "key": signing.key_name(PUBLIC), "blockers": []}
    assert {path.name for path in output.iterdir()} == {
        "MediaGrabber-Native-0.2.0-macos-arm64.tar.gz", "native-release.json", "native-release.json.sig", "SHA256SUMS", "RELEASE_NOTES.md"}
    assert release.verify_release(output, PUBLIC, installed="0.1.9", validator=complete) == "0.2.0"
    assert "REHEARSAL" not in (output / "RELEASE_NOTES.md").read_text()
    with pytest.raises(release.ReleaseError): release.verify_release(output, signing.public_text(OTHER_KEY), validator=complete)
    with pytest.raises(release.ReleaseError): release.verify_release(output, PUBLIC, installed="0.2.0", validator=complete)
    assert "--draft" in release.publish_command(output, "0.2.0") and "--verify-tag" in release.publish_command(output, "0.2.0")


@pytest.mark.parametrize("file", ["native-release.json", "native-release.json.sig", "MediaGrabber-Native-0.2.0-macos-arm64.tar.gz"])
def test_edited_release_files_are_refused(tmp_path, file):
    project(tmp_path); sign(tmp_path, candidate(tmp_path))
    path = tmp_path / "release" / file; data = bytearray(path.read_bytes()); data[len(data) // 2] ^= 1; path.write_bytes(data)
    with pytest.raises((release.ReleaseError, ValueError)): release.verify_release(tmp_path / "release", PUBLIC, validator=complete)


@pytest.mark.parametrize("change,words", [
    ("purpose", "development build"), ("tag", "does not point"), ("media", "FFmpeg"), ("notice", "NODE_LICENSE"),
    ("licence", "no licence"), ("no_key", "No release key")])
def test_an_unready_build_is_not_signed(tmp_path, change, words):
    root = project(tmp_path, key=None if change == "no_key" else PUBLIC)
    app = built(tmp_path, **({"MediaGrabberBuildPurpose": "development-preview"} if change == "purpose" else {}))
    if change == "media": (app / "Contents/Resources/media-build.json").write_text('{"schema": 1, "origin": "local"}')
    elif change == "notice": (app / "Contents/Resources/licenses/NODE_LICENSE").unlink()
    elif change == "licence": (root / "LICENSE").unlink()
    folder = candidate(tmp_path, app)
    options = {"tag_commit": lambda *_: "2" * 40} if change == "tag" else {}
    with pytest.raises(release.ReleaseError, match=words): sign(tmp_path, folder, **options)
    assert not (tmp_path / "release").exists()
    assert not list(tmp_path.glob(".mediagrabber-*")), "No partial files are left behind"


def test_uncommitted_changes_cannot_become_a_candidate(tmp_path):
    with pytest.raises(release.ReleaseError, match="Commit"): candidate(tmp_path, built(tmp_path, MediaGrabberSourceRevision=None))


@pytest.mark.parametrize("change,words", [("key", "no release key"), ("incomplete", "incomplete")])
def test_command_explains_a_refusal_in_one_line(tmp_path, capsys, monkeypatch, change, words):
    app = built(tmp_path, **({signing.UPDATE_KEY: None} if change == "key" else {}))
    if change == "incomplete":
        (app / "Contents/MacOS/MediaGrabberWorker").unlink()
        monkeypatch.setattr("morgan_media_downloader.native_app_update.validate_signature", lambda *_: None)
    assert release.main(["candidate", str(app), str(tmp_path / "output")]) == 1
    error = capsys.readouterr().err
    assert error.startswith("Stopped: ") and words in error and error.count("\n") == 1
    assert not (tmp_path / "output").exists()


def test_wrong_version_wrong_key_or_existing_output_is_refused(tmp_path):
    project(tmp_path); folder = candidate(tmp_path)
    with pytest.raises(release.ReleaseError, match="0.2.0"): sign(tmp_path, folder, approve="0.3.0")
    with pytest.raises(release.ReleaseError, match="different key"): sign(tmp_path, folder, key=OTHER_KEY)
    (tmp_path / "release").mkdir()
    with pytest.raises(release.ReleaseError, match="does not exist yet"): sign(tmp_path, folder)


def test_rehearsal_skips_readiness_but_never_uses_the_real_key(tmp_path):
    root = project(tmp_path, key=signing.public_text(OTHER_KEY)); (root / "LICENSE").unlink()
    folder = candidate(tmp_path)
    assert sign(tmp_path, folder, rehearsal=True)["blockers"]
    assert "REHEARSAL ONLY" in (tmp_path / "release/RELEASE_NOTES.md").read_text()
    shutil.rmtree(tmp_path / "release"); (root / "resources/update-public-key.txt").write_text(PUBLIC)
    with pytest.raises(release.ReleaseError, match="throwaway"): sign(tmp_path, folder, rehearsal=True)


def test_private_key_is_encrypted_private_and_kept_outside_git(tmp_path):
    public_path = tmp_path / "public.txt"; keys = tmp_path / "keys"; keys.mkdir()
    public = release.create_key(keys / "release", PASSPHRASE, public_path=public_path)
    stored = (keys / "release").read_text()
    assert "ENCRYPTED PRIVATE KEY" in stored and (keys / "release").stat().st_mode & 0o777 == 0o600
    assert public_path.read_text().strip() == public
    private = release.load_key(keys / "release", PASSPHRASE)
    signing.verify(b"fixture", signing.sign(b"fixture", private), public)
    with pytest.raises(release.ReleaseError, match="passphrase"): release.load_key(keys / "release", "wrong passphrase")
    with pytest.raises(release.ReleaseError, match="already in use"): release.create_key(keys / "second", PASSPHRASE, public_path=public_path)
    (keys / "release").chmod(0o644)
    with pytest.raises(release.ReleaseError, match="Other users"): release.load_key(keys / "release", PASSPHRASE)

    (tmp_path / "repo/.git").mkdir(parents=True); (tmp_path / "repo/deep").mkdir()
    for path, phrase, words in ((tmp_path / "repo/deep/key", PASSPHRASE, "outside"), (keys / "short", "short", "at least"),
                                (Path("relative"), PASSPHRASE, "full path")):
        with pytest.raises(release.ReleaseError, match=words): release.create_key(path, phrase, public_path=tmp_path / "other.txt")
        assert not path.exists()
    assert not (tmp_path / "other.txt").exists()


@pytest.mark.parametrize("text", ["1.2", "1.2.3.4", "01.2.3", "1.2.3-beta", "", "12345.0.0"])
def test_version_file_accepts_only_what_the_updater_can_compare(tmp_path, text):
    path = tmp_path / "VERSION"; path.write_text(text)
    with pytest.raises(ValueError): native_version(path)


def test_release_workflow_builds_only_from_a_version_tag_and_cannot_publish():
    workflow = (ROOT / ".github/workflows/native-release-candidate.yml").read_text()
    trigger = workflow.split("\non:\n", 1)[1].split("\npermissions:", 1)[0]
    assert re.findall(r"^  (\w+):", trigger, re.M) == ["push"] and "branches" not in trigger and "tags:" in trigger
    assert re.findall(r"^permissions:\n((?:  .*\n)+)", workflow, re.M) == ["  contents: read\n"]
    assert "secrets." not in workflow and "gh release" not in workflow and "native_release.py sign" not in workflow
    assert all(re.search(r"@[0-9a-f]{40} #", line) for line in workflow.splitlines() if "uses:" in line)
    # A colon and space in an unquoted one-line command makes the file unreadable.
    assert not [line for line in workflow.splitlines() if re.match(r"\s+run: (?!\|)", line) and ": " in line.split("run: ", 1)[1]]
