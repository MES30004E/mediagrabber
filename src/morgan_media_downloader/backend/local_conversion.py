"""Narrow local conversion entry point for the native console worker."""
from pathlib import Path
from dataclasses import replace
import os
import stat
from threading import Event
from typing import Callable
from uuid import uuid4

from ..local_converter import ConversionCancelled, convert_local_video, preset_options

NATIVE_PRESETS = {
    "quicktime": "macOS / QuickTime",
    "small-file": "Small File",
    "remux": "Original / Remux",
}
NATIVE_RESOLUTIONS = {"original": "Keep Original", "1080p": "1080p", "720p": "720p"}


def validate_output_name(name: str) -> None:
    if (not name.endswith(".mp4") or name.startswith(".") or len(name.encode("utf-8")) > 180
            or any(c in '/\\:*?"<>|' or ord(c) < 32 or ord(c) == 127 for c in name)):
        raise ValueError("Invalid native conversion output name")


def convert_in_reserved_folder(source_path: str, destination_path: str, device: int, inode: int,
                               *, cancelled: Event | None = None,
                               progress: Callable[[dict[str, object]], None] | None = None,
                               preset: str = "quicktime", resolution: str = "original",
                               subtitles: str = "keep", output_name: str = "Converted.mp4") -> None:
    validate_output_name(output_name)
    if preset not in NATIVE_PRESETS:
        raise ValueError("Unknown native conversion preset")
    if (resolution not in NATIVE_RESOLUTIONS or subtitles not in {"keep", "strip"}
            or (preset == "remux" and resolution != "original")):
        raise ValueError("Invalid native conversion options")
    profile = NATIVE_PRESETS[preset]
    options = profile
    if resolution != "original" or subtitles != "keep":
        options = replace(preset_options(profile), resolution=NATIVE_RESOLUTIONS[resolution])
        if subtitles == "strip":
            options = replace(options, subtitle_mode="Strip subtitles")
    source = Path(source_path)
    destination = Path(destination_path)
    if not all(path.is_absolute() and '..' not in path.parts for path in (source, destination)):
        raise ValueError('Expected local absolute paths')
    if not stat.S_ISREG(source.lstat().st_mode):
        raise ValueError('Expected a regular input file')

    def check_destination():
        entry = destination.lstat()
        if not stat.S_ISDIR(entry.st_mode) or (entry.st_dev, entry.st_ino) != (device, inode):
            raise ValueError('The reserved output folder changed')

    check_destination()
    if any(destination.iterdir()):
        raise ValueError('Expected an empty reserved output folder')
    # Publish with a no-overwrite link after the existing engine finishes and
    # verifies a privately staged output. This never replaces a racing file.
    pending = destination / f'.native-conversion-{uuid4().hex}.mp4'
    output = destination / output_name
    try:
        convert_local_video(str(source), str(pending), options, cancelled=cancelled, progress=progress)
        check_destination()
        entry = pending.lstat()
        if not stat.S_ISREG(entry.st_mode) or entry.st_size <= 0:
            raise ValueError('Expected a verified conversion output')
        if cancelled is not None and cancelled.is_set():
            raise ConversionCancelled()
        os.link(pending, output, follow_symlinks=False)
    finally:
        # Don't touch anything at a replacement path.
        check_destination()
        pending.unlink(missing_ok=True)
