from pathlib import Path
import struct
import sys

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import check_native_window


def fake_png(width, height, marker):
    return b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" + struct.pack(">II", width, height) + marker * 4096


@pytest.mark.parametrize("problem", [None, "missing", "same appearance", "small", "corrupt"])
def test_native_gate_requires_four_distinct_sized_captures(tmp_path, monkeypatch, problem):
    monkeypatch.setenv("MEDIAGRABBER_SMOKE_OUTPUT", str(tmp_path))
    monkeypatch.setenv("MEDIAGRABBER_DEV_PYTHON", "/must-not-be-used")

    def launch(args, *, env, check, timeout):
        assert args == ["/fixture/MediaGrabber", "--native-window-smoke"]
        assert "MEDIAGRABBER_DEV_PYTHON" not in env
        assert check and timeout == 60
        for theme in ("light", "dark"):
            for width, height in ((900, 650), (1180, 820)):
                marker = b"L" if theme == "light" or problem == "same appearance" else b"D"
                path = tmp_path / f"{theme}-{width}x{height}.png"
                if theme == "dark" and width == 900:
                    if problem == "missing":
                        continue
                    if problem == "small":
                        path.write_bytes(fake_png(1, 1, marker))
                        continue
                    if problem == "corrupt":
                        path.write_bytes(b"not an image")
                        continue
                path.write_bytes(fake_png(width, height, marker))

    monkeypatch.setattr(check_native_window.subprocess, "run", launch)
    if problem is None:
        check_native_window.main("/fixture/MediaGrabber")
    else:
        with pytest.raises(ValueError):
            check_native_window.main("/fixture/MediaGrabber")
