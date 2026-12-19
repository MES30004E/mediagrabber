"""Stable media identity is distinct from URLs, titles and queue job IDs."""
from collections.abc import Mapping
import re

_YOUTUBE_VIDEO_ID = re.compile(r"[A-Za-z0-9_-]{11}", re.ASCII)
_MEDIA_KEY = re.compile(r"v1:youtube:[A-Za-z0-9_-]{11}", re.ASCII)


def verified_media_key(value: object) -> str | None:
    """Keep arbitrary identifiers and URLs out of the protocol."""
    return value if isinstance(value, str) and _MEDIA_KEY.fullmatch(value) else None


def identity_from_extraction(info: Mapping[str, object]) -> str:
    """Return a key only for an extractor namespace with validated ID semantics.

    Flat playlist/search entries use ie_key; full entries can include both
    extractor and extractor_key. Conflicting declarations are not trusted.
    Unrecognized sites remain downloadable without duplicate classification.
    """
    labels = [value for key in ("extractor_key", "extractor", "ie_key")
              if (value := info.get(key)) is not None and value != ""]
    if not labels or any(not isinstance(label, str) or label.lower() != "youtube"
                         for label in labels):
        return ""
    media_id = info.get("id")
    if not isinstance(media_id, str) or not _YOUTUBE_VIDEO_ID.fullmatch(media_id):
        return ""
    return f"v1:youtube:{media_id}"
