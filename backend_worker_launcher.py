"""Console entry point for the native app's isolated JSONL worker."""
import json
import os
from pathlib import Path
import sys

from morgan_media_downloader.backend.worker import main
from morgan_media_downloader.paths import find_binary


def report_media_tools() -> int:
    """Local packaging probe, no tool execution or private path output."""
    host = Path(sys.executable).resolve().parent
    result = {}
    for name in ("ffmpeg", "ffprobe"):
        found = find_binary(name)
        result[name] = bool(found and Path(found) == host / name and not Path(found).is_symlink())
    print(json.dumps(result, sort_keys=True))
    return 0 if all(result.values()) else 1


if __name__ == "__main__":
    if sys.argv[1:] == ["--check-bundled-media-tools"] and os.environ.get("MEDIAGRABBER_BUNDLE_PROBE") == "1":
        raise SystemExit(report_media_tools())
    raise SystemExit(main())
