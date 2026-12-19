"""Check the hosted debug app's own-window captures without uploading images."""
from __future__ import annotations

import os
from pathlib import Path
import struct
import subprocess
import sys


def check_capture(path: Path) -> tuple[int, int]:
    data = path.read_bytes()
    if len(data) < 4096 or data[:16] != b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR":
        raise ValueError(f"{path.name}: missing or invalid PNG")
    width, height = struct.unpack(">II", data[16:24])
    if width < 850 or height < 550:
        raise ValueError(f"{path.name}: capture too small ({width}×{height})")
    return width, height


def main(executable: str) -> None:
    output = Path(os.environ["MEDIAGRABBER_SMOKE_OUTPUT"])
    expected = {f"{theme}-{size}.png" for theme in ("light", "dark") for size in ("900x650", "1180x820")}
    if not output.is_absolute() or not output.is_dir() or any(output.iterdir()):
        raise ValueError("Expected a fresh absolute capture directory")
    env = {key: value for key, value in os.environ.items() if not key.startswith("MEDIAGRABBER_DEV_")}
    subprocess.run([executable, "--native-window-smoke"], env=env, check=True, timeout=25)
    if {path.name for path in output.iterdir()} != expected:
        raise ValueError("Expected exactly four native window captures")
    for name in sorted(expected):
        width, height = check_capture(output / name)
        print(f"Verified {name}: {width}×{height} pixels")
    for size in ("900x650", "1180x820"):
        if (output / f"light-{size}.png").read_bytes() == (output / f"dark-{size}.png").read_bytes():
            raise ValueError(f"{size}: Light and Dark captures are identical")


if __name__ == "__main__":
    main(sys.argv[1])
