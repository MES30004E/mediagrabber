"""Check the hosted debug app's own-window captures without uploading images."""
from __future__ import annotations

import os
from contextlib import closing
import sqlite3
from pathlib import Path
import struct
import subprocess
import sys
import wave


def check_capture(path: Path) -> tuple[int, int]:
    data = path.read_bytes()
    if len(data) < 4096 or data[:16] != b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR":
        raise ValueError(f"{path.name}: missing or invalid PNG")
    width, height = struct.unpack(">II", data[16:24])
    if width < 850 or height < 550:
        raise ValueError(f"{path.name}: capture too small ({width}×{height})")
    return width, height


SCREENS = ("download", "library", "history")
THEMES = ("light", "dark")
SIZES = ("900x650", "1180x820")


def verify_captures(output: Path) -> None:
    expected = {f"{screen}-{theme}-{size}.png" for screen in SCREENS for theme in THEMES for size in SIZES}
    if {path.name for path in output.iterdir()} != expected:
        raise ValueError("Expected exactly twelve native window captures")
    for name in sorted(expected):
        width, height = check_capture(output / name)
        print(f"Verified {name}: {width}×{height} pixels")
    for size in SIZES:
        for screen in SCREENS:
            if (output / f"{screen}-light-{size}.png").read_bytes() == (output / f"{screen}-dark-{size}.png").read_bytes():
                raise ValueError(f"{screen} {size}: Light and Dark captures are identical")
        for theme in THEMES:
            if len({(output / f"{screen}-{theme}-{size}.png").read_bytes() for screen in SCREENS}) != len(SCREENS):
                raise ValueError(f"{theme} {size}: native workspace captures are not distinct")


def main(executable: str) -> None:
    output = Path(os.environ["MEDIAGRABBER_SMOKE_OUTPUT"])
    if not output.is_absolute() or not output.is_dir() or any(output.iterdir()):
        raise ValueError("Expected a fresh absolute capture directory")
    prepare_library_fixture(Path(os.environ["MEDIAGRABBER_SMOKE_STATE"]))
    env = {key: value for key, value in os.environ.items() if not key.startswith("MEDIAGRABBER_DEV_")}
    subprocess.run([executable, "--native-window-smoke"], env=env, check=True, timeout=60)
    verify_captures(output)


def prepare_library_fixture(state: Path) -> None:
    """Create a tiny generated PCM file in disposable hosted state."""
    if not state.is_absolute() or state.is_symlink() or not state.is_dir() or any(state.iterdir()):
        raise ValueError("Expected a fresh absolute smoke state directory")
    with (state / "Synthetic Library Fixture.wav").open("xb") as file, wave.open(file, "wb") as output:
        output.setparams((1, 2, 8_000, 0, "NONE", "not compressed"))
        output.writeframes(bytes(16_000))
    # Exercise legacy History inside the signed native app without importing
    # the fallback application or reading any real user's database.
    with closing(sqlite3.connect(state / "downloads.sqlite3")) as database, database:
        database.execute("CREATE TABLE jobs(id TEXT PRIMARY KEY,status TEXT,title TEXT,output_file TEXT,updated_at TEXT)")
        database.execute("INSERT INTO jobs VALUES(?,?,?,?,?)", (
            "0a2fb9b7-506c-4c4b-ad0f-d198f46ce521", "Completed", "Synthetic earlier download",
            str(state / "Synthetic Library Fixture.wav"), "2026-12-19T12:00:00+00:00",
        ))


if __name__ == "__main__":
    main(sys.argv[1])
