"""Make and sign native release files. Nothing here publishes anything.

  create-key KEY_FILE                 Owner only, once. Asks for a passphrase.
  candidate APP OUTPUT                Package a built app as an unapproved candidate.
  sign CANDIDATE KEY_FILE OUTPUT --approve VERSION
                                      Owner only. Turns a candidate into release files.
  verify FOLDER [--key PUBLIC_KEY]    Accept or refuse release files as the app would.

See docs/RELEASE_PROCESS.md.
"""
from __future__ import annotations

import argparse
import getpass
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from morgan_media_downloader import release_signing as signing  # noqa: E402
from morgan_media_downloader.app_archives import _extract_archive, _validate_manifest, build_development_archive  # noqa: E402
from morgan_media_downloader.app_installation import NATIVE  # noqa: E402
from morgan_media_downloader.app_updates import API, REPOSITORY, AppUpdateError, AppUpdateManager  # noqa: E402
from morgan_media_downloader.native_app_update import bundle_version, validate_native_bundle  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
PUBLIC_KEY = ROOT / "resources/update-public-key.txt"
MINIMUM_PASSPHRASE = 12


class ReleaseError(RuntimeError):
    pass


def _write_new(path: Path, data: bytes, mode: int):
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode)
    with os.fdopen(descriptor, "wb") as stream:
        stream.write(data); stream.flush(); os.fsync(stream.fileno())


def create_key(path: Path, passphrase: str, *, public_path: Path = PUBLIC_KEY) -> str:
    from Cryptodome.PublicKey import ECC
    path = path.expanduser()
    if not path.is_absolute() or not path.parent.is_dir(): raise ReleaseError("Give a full path in an existing folder")
    folder = path.parent.resolve()
    if any((parent / ".git").exists() for parent in (folder, *folder.parents)):
        raise ReleaseError("Keep the private key outside this project and any other Git folder")
    if len(passphrase) < MINIMUM_PASSPHRASE: raise ReleaseError(f"Use a passphrase of at least {MINIMUM_PASSPHRASE} characters")
    if public_path.exists() or public_path.is_symlink():
        raise ReleaseError("A public key is already in use. Replacing it strands every installed copy; see docs/RELEASE_PROCESS.md")
    private = ECC.generate(curve="ed25519")
    encrypted = private.export_key(format="PEM", passphrase=passphrase, use_pkcs8=True,
                                   protection="PBKDF2WithHMAC-SHA512AndAES256-CBC", prot_params={"iteration_count": 600_000})
    _write_new(path, encrypted.encode() + b"\n", 0o600)
    public = signing.public_text(private)
    _write_new(public_path, public.encode() + b"\n", 0o644)
    return public


def load_key(path: Path, passphrase: str):
    from Cryptodome.PublicKey import ECC
    path = path.expanduser()
    if path.is_symlink() or not path.is_file(): raise ReleaseError("The private key file was not found")
    if path.stat().st_mode & 0o077: raise ReleaseError("Other users can read the private key. Run chmod 600 on it first")
    try: key = ECC.import_key(path.read_text(), passphrase=passphrase)
    except (ValueError, IndexError, TypeError): raise ReleaseError("The private key could not be opened with that passphrase") from None
    if key.curve != "Ed25519" or not key.has_private(): raise ReleaseError("That is not a MediaGrabber release key")
    return key


def _plist(app: Path) -> dict:
    with (app / "Contents/Info.plist").open("rb") as stream: return plistlib.load(stream)


def _tag_commit(version: str, root: Path) -> str | None:
    result = subprocess.run(["git", "-C", str(root), "rev-parse", "--verify", "--quiet", f"refs/tags/v{version}^{{commit}}"],
                            capture_output=True, text=True)
    return result.stdout.strip() if result.returncode == 0 else None


def blockers(app: Path, *, root: Path = ROOT, tag_commit=_tag_commit) -> list[str]:
    """Reasons this build must not be given to other people."""
    info, resources, found = _plist(app), app / "Contents/Resources", []
    version, revision = bundle_version(app), info.get("MediaGrabberSourceRevision")
    if info.get("MediaGrabberBuildPurpose") != "release": found.append("It is a development build, not a release build")
    if not isinstance(revision, str): found.append("It was built from uncommitted changes")
    elif tag_commit(version, root) != revision: found.append(f"Tag v{version} does not point at the commit it was built from")
    try: media = json.loads((resources / "media-build.json").read_bytes())
    except (OSError, ValueError): media = {}
    if not isinstance(media, dict) or not media.get("sources"):
        found.append("Its FFmpeg is a local copy, not built from verified source")
    for name in ("NODE_LICENSE", "bgutil-ytdlp-pot-provider/LICENSE", "media"):
        if not (resources / "licenses" / name).exists(): found.append(f"The {name} notice is missing")
    if not any((root / name).is_file() for name in ("LICENSE", "LICENSE.md", "LICENSE.txt")):
        found.append("MediaGrabber has no licence of its own yet")
    try: expected = (root / "resources/update-public-key.txt").read_text().strip()
    except OSError: expected = None
    if expected is None: found.append("No release key has been created")
    elif signing.app_key(app) != expected: found.append("It does not trust the project's release key")
    return found


def make_candidate(app: Path, output: Path, *, validator=validate_native_bundle) -> dict:
    revision = _plist(app).get("MediaGrabberSourceRevision")
    if not isinstance(revision, str): raise ReleaseError("Commit every change first, then build again")
    if signing.app_key(app) is None:
        raise ReleaseError("This app has no release key, so it could never update. Create the key first; see docs/RELEASE_PROCESS.md")
    return build_development_archive(app, output, bundle_version(app), revision, validator=validator, product=NATIVE)


def _read_candidate(folder: Path) -> tuple[dict, bytes, Path]:
    raw = (folder / NATIVE.manifest_name).read_bytes()
    if len(raw) > 65536: raise ReleaseError("Unexpected release description")
    manifest = json.loads(raw)
    return manifest, raw, folder / str(manifest.get("asset", {}).get("name", ""))


def sign_release(candidate: Path, private, output: Path, *, approve: str, rehearsal: bool = False, root: Path = ROOT,
                 validator=validate_native_bundle, tag_commit=_tag_commit) -> dict:
    manifest, _raw, archive = _read_candidate(candidate)
    _validate_manifest(manifest, channel="development", product=NATIVE)
    version, public = manifest["version"], signing.public_text(private)
    if approve != version: raise ReleaseError(f"This candidate is version {version}, not {approve}")
    try: project_key = (root / "resources/update-public-key.txt").read_text().strip()
    except OSError: project_key = None
    if rehearsal and public == project_key: raise ReleaseError("Rehearse with a throwaway key, never the real one")
    if output.exists() or output.is_symlink(): raise ReleaseError("Choose an output folder that does not exist yet")
    with tempfile.TemporaryDirectory(prefix=".mediagrabber-release-", dir=output.parent) as temporary:
        app = _extract_archive(archive, manifest, Path(temporary) / "app", validator=validator, channel="development", product=NATIVE)
        if signing.app_key(app) != public: raise ReleaseError("This app trusts a different key, so its users could never update")
        found = blockers(app, root=root, tag_commit=tag_commit)
        if found and not rehearsal: raise ReleaseError("Not ready to release:\n- " + "\n- ".join(found))
        release = Path(temporary) / "release"; release.mkdir()
        manifest.update(channel="stable", publication_approved=True)
        raw = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode()
        shutil.copyfile(archive, release / archive.name)
        (release / NATIVE.manifest_name).write_bytes(raw)
        (release / NATIVE.signature_name).write_bytes(signing.sign(raw, private))
        names = [archive.name, NATIVE.manifest_name, NATIVE.signature_name]
        sums = [f"{hashlib.sha256((release / name).read_bytes()).hexdigest()}  {name}\n" for name in names]
        (release / "SHA256SUMS").write_text("".join(sums))
        (release / "RELEASE_NOTES.md").write_text(
            ("# REHEARSAL ONLY — do not publish\n\n" if rehearsal else "") +
            f"# MediaGrabber {version}\n\nFor Apple Silicon Macs with macOS {manifest['minimum_macos']} or later.\n\n"
            "Write what changed here before publishing.\n\n"
            "This app is not notarised by Apple, so macOS may ask you to confirm the first time you open it.\n\n"
            f"Source commit: {manifest['source_commit']}\nRelease key: {signing.key_name(public)}\n")
        verify_release(release, public, validator=validator)
        release.rename(output)
    return {"version": version, "key": signing.key_name(public), "blockers": found}


def verify_release(folder: Path, public: str, *, installed: str = "0.0.0", validator=validate_native_bundle) -> str:
    """Offer the files to the app's own updater, as GitHub would list them."""
    manifest, _raw, archive = _read_candidate(folder)
    version = manifest.get("version")
    if not isinstance(version, str) or archive.parent != folder: raise ReleaseError("Unexpected release description")
    files = {name: folder / name for name in (NATIVE.manifest_name, NATIVE.signature_name, archive.name)}
    prefix = f"{REPOSITORY}/releases/download/v{version}/"
    listing = json.dumps({"tag_name": f"v{version}", "draft": False, "prerelease": False,
        "html_url": f"{REPOSITORY}/releases/tag/v{version}", "assets": [
            {"name": name, "state": "uploaded", "size": path.stat().st_size, "browser_download_url": prefix + name,
             "digest": "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()} for name, path in files.items()]}).encode()

    def fetch(url, _limit): return listing if url == API else files[url.removeprefix(prefix)].read_bytes()
    def download(url, destination, _size, _cancel, _progress): shutil.copyfile(files[url.removeprefix(prefix)], destination)

    with tempfile.TemporaryDirectory(prefix=".mediagrabber-verify-", dir=folder.parent) as temporary:
        manager = AppUpdateManager(Path(temporary) / "updates", installed, fetcher=fetch, downloader=download, validator=validator,
                                   platform_info=lambda: ("darwin", "arm64", "999.0"), product=NATIVE, trusted_key=public)
        try: return manager.stage_latest(threading.Event(), lambda _event: None)["staged_version"]
        except AppUpdateError as error: raise ReleaseError(f"The app would refuse this release: {error}") from None


def publish_command(folder: Path, version: str) -> str:
    names = ["*.tar.gz", NATIVE.manifest_name, NATIVE.signature_name, "SHA256SUMS"]
    files = " ".join(f'"{folder}"/{name}' for name in names)
    return f'gh release create v{version} --repo MES30004E/mediagrabber --verify-tag --draft --notes-file "{folder}/RELEASE_NOTES.md" {files}'


def main(arguments=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("create-key"); one.add_argument("key", type=Path)
    one = commands.add_parser("candidate"); one.add_argument("app", type=Path); one.add_argument("output", type=Path)
    one = commands.add_parser("sign"); one.add_argument("candidate", type=Path); one.add_argument("key", type=Path)
    one.add_argument("output", type=Path); one.add_argument("--approve", required=True, metavar="VERSION")
    one = commands.add_parser("verify"); one.add_argument("folder", type=Path); one.add_argument("--key", type=Path, default=PUBLIC_KEY)
    options = parser.parse_args(arguments)
    try:
        if options.command == "create-key":
            passphrase = getpass.getpass("New passphrase: ")
            if passphrase != getpass.getpass("Same passphrase again: "): raise ReleaseError("The passphrases did not match")
            public = create_key(options.key, passphrase)
            print(f"Private key saved to {options.key}. Back it up; it cannot be replaced.\n"
                  f"Public key {signing.key_name(public)} saved to {PUBLIC_KEY.relative_to(ROOT)}. Commit that file.")
        elif options.command == "candidate":
            manifest = make_candidate(options.app.resolve(), options.output.absolute())
            print(f"Candidate {manifest['version']} is in {options.output}. It is not signed or approved.")
            for reason in blockers(options.app.resolve()): print(f"Not ready to release: {reason}")
        elif options.command == "sign":
            private = load_key(options.key, getpass.getpass("Release key passphrase: "))
            result = sign_release(options.candidate.resolve(), private, options.output.absolute(), approve=options.approve)
            print(f"Signed {result['version']} with key {result['key']}. Nothing has been published.\n"
                  "Edit RELEASE_NOTES.md, then create a draft on GitHub yourself with:\n\n"
                  + publish_command(options.output.absolute(), result["version"]))
        else:
            version = verify_release(options.folder.resolve(), options.key.read_text())
            print(f"The app would accept version {version}.")
    except (RuntimeError, OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Stopped: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__": raise SystemExit(main())
