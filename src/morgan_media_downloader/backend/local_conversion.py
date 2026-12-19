"""Narrow local conversion entry point for the native console worker."""
from pathlib import Path
from dataclasses import replace
import ctypes
import os
import stat
import sys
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


class ReservationChanged(ValueError):
    """The selected output location is no longer the reserved directory."""


def _publish_exclusively(directory: int, pending: str, output: str) -> None:
    if sys.platform == "darwin":
        # Darwin <sys/stdio.h>: RENAME_EXCL. Use names relative to the
        # verified directory rather than following its original path again.
        rename_exclusive = ctypes.CDLL(None, use_errno=True).renameatx_np
        rename_exclusive.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
        rename_exclusive.restype = ctypes.c_int
        if rename_exclusive(directory, os.fsencode(pending), directory, os.fsencode(output), 0x00000004) != 0:
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code))
    else:
        os.link(pending, output, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)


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

    def check_destination(entry):
        if not stat.S_ISDIR(entry.st_mode) or (entry.st_dev, entry.st_ino) != (device, inode):
            raise ReservationChanged('The reserved output folder changed')

    def check_path():
        try:
            check_destination(destination.lstat())
        except FileNotFoundError:
            raise ReservationChanged('The reserved output folder changed') from None

    check_path()
    try:
        directory = os.open(destination, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except (FileNotFoundError, NotADirectoryError):
        raise ReservationChanged('The reserved output folder changed') from None
    try:
        check_destination(os.fstat(directory))
        if os.listdir(directory):
            raise ValueError('Expected an empty reserved output folder')
        pending = destination / f'.native-conversion-{uuid4().hex}.mp4'
        try:
            convert_local_video(str(source), str(pending), options, cancelled=cancelled, progress=progress)
            check_path()
            entry = os.stat(pending.name, dir_fd=directory, follow_symlinks=False)
            if not stat.S_ISREG(entry.st_mode) or entry.st_size <= 0:
                raise ValueError('Expected a verified conversion output')
            if cancelled is not None and cancelled.is_set():
                raise ConversionCancelled()
            _publish_exclusively(directory, pending.name, output_name)
        finally:
            # The descriptor still addresses the owned folder if its path changes.
            try:
                os.unlink(pending.name, dir_fd=directory)
            except FileNotFoundError:
                pass
    finally:
        os.close(directory)
