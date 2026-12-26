"""Stable media identity is distinct from URLs, titles and queue job IDs."""
from collections.abc import Mapping
import re

_VIDEO_IDS = {
    "youtube": re.compile(r"[A-Za-z0-9_-]{11}", re.ASCII),
    "vimeo": re.compile(r"[1-9][0-9]{0,19}", re.ASCII),
    # yt-dlp may surface a public x ID or a case-sensitive k ID. Do not
    # guess that two different IDs refer to the same item. Keep full keys
    # below the shared archive reader's 64-byte bound.
    "dailymotion": re.compile(r"[xk][A-Za-z0-9]{1,47}", re.ASCII),
}


def verified_media_key(value: object) -> str | None:
    """Keep arbitrary identifiers and URLs out of the protocol."""
    if not isinstance(value, str) or len(value) > 64 or not value.startswith("v1:"):
        return None
    namespace, _, media_id = value[3:].partition(":")
    pattern = _VIDEO_IDS.get(namespace)
    return value if pattern is not None and pattern.fullmatch(media_id) else None


def identity_from_extraction(info: Mapping[str, object]) -> str:
    """Return a key only for an extractor namespace with validated ID semantics.

    Flat playlist/search entries use ie_key; full entries can include both
    extractor and extractor_key. Conflicting declarations are not trusted.
    Unrecognized sites remain downloadable without duplicate classification.
    """
    if info.get("_type") not in (None, "video", "url", "url_transparent") or info.get("entries") is not None:
        return ""
    labels = [value for key in ("extractor_key", "extractor", "ie_key")
              if (value := info.get(key)) is not None and value != ""]
    if not labels or not all(isinstance(label, str) and label.isascii() for label in labels):
        return ""
    namespace = labels[0].lower()
    pattern = _VIDEO_IDS.get(namespace)
    if pattern is None or any(label.lower() != namespace for label in labels):
        return ""
    media_id = info.get("id")
    if not isinstance(media_id, str) or not pattern.fullmatch(media_id):
        return ""
    return f"v1:{namespace}:{media_id}"
