import struct

import pytest
from PIL import Image, ImageDraw, PngImagePlugin

from scripts.check_native_window import SCREENS, SIZES, THEMES, check_capture, verify_captures


@pytest.mark.parametrize("media_tools", [False, True])
def test_native_capture_check_requires_distinct_workspaces_and_appearances(tmp_path, media_tools):
    screens = (*SCREENS, "convert", "batch") if media_tools else SCREENS
    for index, screen in enumerate(screens):
        for appearance, theme in enumerate(THEMES):
            for size in SIZES:
                width, height = map(int, size.split("x"))
                name = f"{screen}-{theme}-{size}.png"
                capture = Image.new("RGB", (width, height), (230, 230, 230))
                ImageDraw.Draw(capture).rectangle((0, 0, 100, 100), fill=(index * 40, appearance * 90, 60))
                capture.save(tmp_path / name)
    verify_captures(tmp_path, media_tools=media_tools)
    if not media_tools:
        unexpected = tmp_path / "batch-light-900x650.png"
        unexpected.write_bytes((tmp_path / "download-light-900x650.png").read_bytes())
        with pytest.raises(ValueError, match="exactly 18"):
            verify_captures(tmp_path, media_tools=False)
        unexpected.unlink()
    duplicate = tmp_path / ("batch-light-900x650.png" if media_tools else "library-light-900x650.png")
    metadata = PngImagePlugin.PngInfo()
    metadata.add_text("Comment", "different PNG bytes, identical rendered pixels")
    with Image.open(tmp_path / "download-light-900x650.png") as source:
        source.save(duplicate, pnginfo=metadata)
    with pytest.raises(ValueError, match="native workspace captures are not distinct"):
        verify_captures(tmp_path, media_tools=media_tools)
    duplicate.unlink()
    with pytest.raises(ValueError, match=f"exactly {len(screens) * len(SIZES) * len(THEMES)}"):
        verify_captures(tmp_path, media_tools=media_tools)


def test_capture_check_rejects_blank_and_header_only_screens(tmp_path):
    capture = tmp_path / "screen.png"
    Image.new("RGB", (900, 650), "white").save(capture)
    with pytest.raises(ValueError, match="capture appears blank"):
        check_capture(capture)
    capture.write_bytes(b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" + struct.pack(">II", 900, 650) + b"\0" * 4096)
    with pytest.raises(ValueError, match="missing or invalid PNG"):
        check_capture(capture)


def test_compact_capture_uses_its_own_size_budget(tmp_path):
    path = tmp_path / "compact.png"
    image = Image.new("RGB", (720, 520), "white")
    ImageDraw.Draw(image).rectangle((0, 0, 90, 90), fill="black")
    image.save(path)
    assert check_capture(path, compact=True)[:2] == (720, 520)
    with pytest.raises(ValueError, match="capture too small"):
        check_capture(path)
