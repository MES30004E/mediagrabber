"""Development archive preparation and channel-specific integrity-checked staging."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import posixpath
import re
import stat
import struct
import tarfile
import tempfile
import unicodedata

from . import DISPLAY_NAME
from .app_installation import FALLBACK, tree_digest, validate_signature

APP_NAME = f"{DISPLAY_NAME}.app"
LEGACY_APP_NAME = "Morgan Media Downloader.app"
MAX_ARCHIVE_BYTES = 2_147_483_648
MAX_EXPANDED_BYTES = 6_442_450_944
MAX_MEMBERS = 100_000
VERSION = re.compile(r"[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}")


def _digest(path):
    with path.open("rb") as stream: return hashlib.file_digest(stream, "sha256").hexdigest()


def _asset_name(version, *, legacy=False, product=FALLBACK):
    if not isinstance(version, str) or not VERSION.fullmatch(version): raise ValueError("Invalid app version")
    prefix = "Morgan-Media-Downloader" if legacy else product.archive_prefix
    return f"{prefix}-{version}-macos-arm64.tar.gz"


def _archive_root(version, name, product=FALLBACK):
    if name == _asset_name(version, product=product): return APP_NAME
    if product.accepts_legacy_name and name == _asset_name(version, legacy=True): return LEGACY_APP_NAME
    raise ValueError("Invalid candidate asset")


def _bundle_metadata(app, version, product=FALLBACK):
    with (app / "Contents/Info.plist").open("rb") as stream: info = plistlib.load(stream)
    executable = info.get("CFBundleExecutable")
    if (info.get("CFBundleIdentifier") != product.bundle_id or executable not in product.executables or
            info.get("CFBundleShortVersionString", info.get("CFBundleVersion")) != version):
        raise ValueError("Bundle identity/version does not match candidate")
    minimum = info.get("LSMinimumSystemVersion")
    if not isinstance(minimum, str) or not re.fullmatch(r"[0-9]{1,3}\.[0-9]{1,3}", minimum):
        raise ValueError("Missing or invalid minimum macOS version")
    with (app / "Contents/MacOS" / executable).open("rb") as stream: header = stream.read(8)
    if header != struct.pack("<II", 0xFEEDFACF, 0x0100000C): raise ValueError("Candidate is not a thin arm64 Mach-O application")
    return minimum


def _entries(archive, bundle_name):
    members, names, size = [], set(), 0
    for entry in archive:
        path = PurePosixPath(entry.name)
        canonical = unicodedata.normalize("NFC", str(path)).casefold()
        if (path.is_absolute() or ".." in path.parts or not path.parts or path.parts[0] != bundle_name or
                canonical in names or not (entry.isfile() or entry.isdir() or entry.issym())):
            raise ValueError("Unsafe or duplicate app archive entry")
        if entry.issym():
            link = PurePosixPath(entry.linkname)
            resolved = posixpath.normpath(posixpath.join(str(path.parent), entry.linkname))
            if link.is_absolute() or not (resolved == bundle_name or resolved.startswith(bundle_name + "/")):
                raise ValueError("App archive symlink escapes bundle")
        size += max(0, entry.size)
        if len(members) >= MAX_MEMBERS or size > MAX_EXPANDED_BYTES: raise ValueError("App archive exceeds extraction limit")
        names.add(canonical); members.append(entry)
    if not members: raise ValueError("Empty app archive")
    return members


def _new_destination(destination):
    destination = Path(destination).absolute()
    if destination.exists() or destination.is_symlink(): raise FileExistsError(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    return destination.parent.resolve(strict=True) / destination.name


def _contained_links(app):
    root = app.resolve(strict=True)
    for path in app.rglob("*"):
        if not path.is_symlink(): continue
        try: target = path.resolve()
        except (OSError, RuntimeError) as error: raise ValueError("Invalid app symlink graph") from error
        if not target.is_relative_to(root): raise ValueError("Resolved app symlink escapes bundle")


def build_development_archive(app, destination, version, commit, *, validator=validate_signature, product=FALLBACK):
    name = _asset_name(version, product=product)
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{40}", commit): raise ValueError("Invalid source commit")
    app = Path(app).resolve(strict=True)
    if app.name not in (APP_NAME, LEGACY_APP_NAME) or not app.is_dir(): raise ValueError("Unexpected app bundle")
    _contained_links(app)
    minimum = _bundle_metadata(app, version, product)
    validator(app)
    if Path(destination).resolve().is_relative_to(app): raise ValueError("Candidate output must be separate from its source bundle")
    destination = _new_destination(destination)
    with tempfile.TemporaryDirectory(prefix=".morgan-archive-", dir=destination.parent) as temporary:
        output = Path(temporary) / "candidate"; output.mkdir()
        asset = output / name
        with tarfile.open(asset, "x:gz", dereference=False) as archive:
            for path in [app, *sorted(app.rglob("*"))]:
                info = archive.gettarinfo(str(path), str(Path(APP_NAME) / path.relative_to(app)))
                if stat.S_ISREG(path.lstat().st_mode):
                    # Materialize hard-linked inputs as ordinary files. The
                    # receiving format accepts only files, directories, symlinks.
                    info.type = tarfile.REGTYPE; info.linkname = ""; info.size = path.stat().st_size
                    with path.open("rb") as stream: archive.addfile(info, stream)
                else: archive.addfile(info)
        if asset.stat().st_size > MAX_ARCHIVE_BYTES: raise ValueError("Candidate archive exceeds size limit")
        with tarfile.open(asset, "r:gz") as archive: _entries(archive, APP_NAME)
        manifest = {"schema": 1, "channel": "development", "publication_approved": False,
                    "version": version, "source_commit": commit, "platform": "macos", "architecture": "arm64",
                    "minimum_macos": minimum,
                    "asset": {"name": name, "size": asset.stat().st_size, "sha256": _digest(asset)}}
        if product.signature_name:
            # The signature then covers the exact app, not only its archive.
            manifest["bundle_sha256"] = tree_digest(app)
        manifest_path = output / product.manifest_name
        manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
        (output / "SHA256SUMS").write_text(f"{manifest['asset']['sha256']}  {name}\n{_digest(manifest_path)}  {product.manifest_name}\n")
        (output / "RELEASE_NOTES.md").write_text(f"# {DISPLAY_NAME} {version} — development candidate\n\n"
            f"Source commit: {commit}\n\nApple Silicon; minimum macOS {minimum}.\n\n"
            "Not approved for publication. Not a stable release, Developer ID signing, notarisation or licensing clearance.\n"
            "Live authenticated downloads, supported destination, complete source/licence obligations and explicit release approval remain separate gates.\n")
        validator(app)
        if destination.exists() or destination.is_symlink(): raise FileExistsError(destination)
        output.rename(destination)
    return manifest


def _validate_manifest(manifest, *, channel="development", product=FALLBACK):
    if not isinstance(manifest, dict): raise ValueError("Invalid development manifest")
    if (channel not in {"development", "stable"} or type(manifest.get("schema")) is not int or manifest["schema"] != 1 or
            manifest.get("channel") != channel or manifest.get("publication_approved") is not (channel == "stable") or
            manifest.get("platform") != "macos" or manifest.get("architecture") != "arm64"):
        raise ValueError("Not a supported candidate for the selected channel")
    if not isinstance(manifest.get("source_commit"), str) or not re.fullmatch(r"[0-9a-f]{40}", manifest["source_commit"]):
        raise ValueError("Invalid source commit")
    asset = manifest.get("asset")
    if (not isinstance(asset, dict) or type(asset.get("size")) is not int or
            not 0 < asset["size"] <= MAX_ARCHIVE_BYTES or not isinstance(asset.get("sha256"), str) or
            not re.fullmatch(r"[0-9a-f]{64}", asset["sha256"])):
        raise ValueError("Invalid candidate asset")
    if product.signature_name and (not isinstance(manifest.get("bundle_sha256"), str)
                                   or not re.fullmatch(r"[0-9a-f]{64}", manifest["bundle_sha256"])):
        raise ValueError("Missing app contents digest")
    _archive_root(manifest.get("version"), asset.get("name"), product)
    return asset


def _extract_archive(archive, manifest, destination, *, validator, channel, product=FALLBACK):
    asset = _validate_manifest(manifest, channel=channel, product=product)
    bundle_name = _archive_root(manifest["version"], asset["name"], product)
    archive = Path(archive)
    with archive.open("rb") as source, tempfile.TemporaryFile(mode="w+b") as snapshot:
        if archive.name != asset["name"] or os.fstat(source.fileno()).st_size != asset["size"]:
            raise ValueError("Candidate archive integrity check failed")
        copied = 0
        while chunk := source.read(1_048_576):
            copied += len(chunk)
            if copied > asset["size"]: raise ValueError("Candidate archive integrity check failed")
            snapshot.write(chunk)
        snapshot.seek(0)
        if copied != asset["size"] or hashlib.file_digest(snapshot, "sha256").hexdigest() != asset["sha256"]:
            raise ValueError("Candidate archive integrity check failed")
        snapshot.seek(0)
        # The unlinked private snapshot is both hashed and parsed. Neither
        # pathname replacement nor writes to the caller's inode can alter it.
        with tarfile.open(fileobj=snapshot, mode="r:gz") as stream:
            members = _entries(stream, bundle_name)
            destination = _new_destination(destination)
            with tempfile.TemporaryDirectory(prefix=".morgan-extract-", dir=destination.parent) as temporary:
                output = Path(temporary) / "candidate"; output.mkdir()
                stream.extractall(output, members=members, filter="data")
                app = output / bundle_name
                _contained_links(app)
                if _bundle_metadata(app, manifest["version"], product) != manifest.get("minimum_macos"):
                    raise ValueError("Candidate deployment metadata mismatch")
                if product.signature_name and tree_digest(app) != manifest["bundle_sha256"]:
                    raise ValueError("Candidate contents do not match the manifest")
                validator(app)
                if destination.exists() or destination.is_symlink(): raise FileExistsError(destination)
                output.rename(destination)
    return destination / bundle_name


def extract_development_archive(archive, manifest, destination, *, validator=validate_signature):
    return _extract_archive(archive, manifest, destination, validator=validator, channel="development")


def extract_release_archive(archive, manifest, destination, *, validator=validate_signature, product=FALLBACK):
    """Stage a stable contract; this never approves publication or installs it."""
    return _extract_archive(archive, manifest, destination, validator=validator, channel="stable", product=product)
