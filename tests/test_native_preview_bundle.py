from pathlib import Path
import plistlib
import stat
import sys

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from stage_native_preview import stage


def test_stage_preserves_original_icon_and_never_overwrites_an_existing_bundle(tmp_path):
    executable = tmp_path / "built"
    executable.write_bytes(b"fixture executable")
    icon = Path(__file__).resolve().parents[1] / "resources" / "AppIcon.icns"
    first = stage(executable, icon, tmp_path)
    second = stage(executable, icon, tmp_path)
    assert first != second
    assert first.name == second.name == "MediaGrabber.app"
    contents = first / "Contents"
    metadata = plistlib.loads((contents / "Info.plist").read_bytes())
    assert metadata["CFBundleName"] == metadata["CFBundleDisplayName"] == "MediaGrabber"
    assert metadata["CFBundleIdentifier"] == "com.mediagrabber.preview"
    assert metadata["CFBundlePackageType"] == "APPL"
    assert (contents / "Resources" / metadata["CFBundleIconFile"]).read_bytes() == icon.read_bytes()
    binary = contents / "MacOS" / metadata["CFBundleExecutable"]
    assert binary.read_bytes() == executable.read_bytes()
    assert binary.stat().st_mode & stat.S_IXUSR


@pytest.mark.parametrize("bad_input", ["missing", "bad icon", "symlink"])
def test_invalid_inputs_do_not_create_preview_bundles(tmp_path, bad_input):
    executable = tmp_path / "built"
    icon = tmp_path / "AppIcon.icns"
    icon.write_bytes(b"icns fixture")
    if bad_input == "bad icon":
        executable.touch()
        icon.write_bytes(b"impostor")
    if bad_input == "symlink":
        executable.symlink_to(icon)
    with pytest.raises(ValueError):
        stage(executable, icon, tmp_path)
    assert not list(tmp_path.glob("native-preview-*"))
