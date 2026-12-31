"""Ed25519 signatures for native releases. The app holds only a public key."""
from __future__ import annotations

import base64
import binascii
import hashlib
from pathlib import Path
import plistlib

UPDATE_KEY = "MediaGrabberUpdateKey"  # Info.plist entry, covered by the app's own code signature.
MAX_SIGNATURE_BYTES = 128
# Stops a signature made for anything else from being accepted here.
_CONTEXT = b"MediaGrabber native release 1\n"


class SignatureError(ValueError):
    pass


def _raw(value, length: int) -> bytes:
    if isinstance(value, bytes): value = value.decode("ascii", "replace")
    if not isinstance(value, str) or len(value) > MAX_SIGNATURE_BYTES: raise SignatureError("Unreadable release key or signature")
    try: raw = base64.b64decode(value.strip(), validate=True)
    except (binascii.Error, ValueError): raise SignatureError("Unreadable release key or signature") from None
    if len(raw) != length: raise SignatureError("Unreadable release key or signature")
    return raw


def _public_key(public: str):
    from Cryptodome.Signature import eddsa
    try: return eddsa.import_public_key(_raw(public, 32))
    except SignatureError: raise
    except ValueError: raise SignatureError("Invalid release key") from None


def key_name(public: str) -> str:
    """A short fingerprint for people to compare."""
    digest = hashlib.sha256(_raw(public, 32)).hexdigest()
    return "-".join(digest[i:i + 4] for i in range(0, 16, 4))


def verify(manifest: bytes, signature, public: str):
    from Cryptodome.Signature import eddsa
    key, raw = _public_key(public), _raw(signature, 64)
    try: eddsa.new(key, "rfc8032").verify(_CONTEXT + manifest, raw)
    except ValueError: raise SignatureError("Release signature does not match") from None


def sign(manifest: bytes, private) -> bytes:
    from Cryptodome.Signature import eddsa
    return base64.b64encode(eddsa.new(private, "rfc8032").sign(_CONTEXT + manifest)) + b"\n"


def public_text(private) -> str:
    return base64.b64encode(private.public_key().export_key(format="raw")).decode()


def app_key(app: Path) -> str | None:
    """The key this app trusts for its next update, or None if it has none."""
    try:
        with (app / "Contents/Info.plist").open("rb") as stream: value = plistlib.load(stream).get(UPDATE_KEY)
        _public_key(value)
        return value
    except (OSError, SignatureError, plistlib.InvalidFileException, AttributeError): return None
