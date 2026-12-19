import struct

import pytest

from scripts.check_native_window import SCREENS, SIZES, THEMES, verify_captures


@pytest.mark.parametrize("media_tools", [False, True])
def test_native_capture_check_requires_distinct_workspaces_and_appearances(tmp_path, media_tools):
    # The check reads only the PNG signature and dimensions; these are
    # synthetic headers, not screenshots or substitutes for hosted UI QA.
    header = b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" + struct.pack(">II", 900, 650)
    screens = (*SCREENS, "convert") if media_tools else SCREENS
    for screen in screens:
        for theme in THEMES:
            for size in SIZES:
                name = f"{screen}-{theme}-{size}.png"
                (tmp_path / name).write_bytes(header + name.encode().ljust(4096, b"\0"))
    verify_captures(tmp_path, media_tools=media_tools)
    duplicate = tmp_path / "library-light-900x650.png"
    duplicate.write_bytes((tmp_path / "download-light-900x650.png").read_bytes())
    with pytest.raises(ValueError, match="native workspace captures are not distinct"):
        verify_captures(tmp_path, media_tools=media_tools)
    duplicate.unlink()
    with pytest.raises(ValueError, match=f"exactly {len(screens) * 4}"):
        verify_captures(tmp_path, media_tools=media_tools)
