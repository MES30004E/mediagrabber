from pathlib import Path

import pytest

from morgan_media_downloader.backend import local_conversion


def test_native_conversion_uses_existing_engine_and_keeps_original(tmp_path, monkeypatch):
    source = tmp_path / 'original.mov'
    source.write_bytes(b'original')
    destination = tmp_path / 'reserved'
    destination.mkdir()
    identity = destination.stat()

    def convert(path, output, profile):
        assert Path(path) == source and profile == 'macOS / QuickTime'
        Path(output).write_bytes(b'verified output')

    monkeypatch.setattr(local_conversion, 'convert_local_video', convert)
    local_conversion.convert_in_reserved_folder(str(source), str(destination), identity.st_dev, identity.st_ino)
    assert list(destination.iterdir()) == [destination / 'Converted.mp4']
    assert (destination / 'Converted.mp4').read_bytes() == b'verified output'
    assert source.read_bytes() == b'original'


def test_native_conversion_never_overwrites_a_file_that_appears_during_conversion(tmp_path, monkeypatch):
    source = tmp_path / 'original.mov'
    source.write_bytes(b'original')
    destination = tmp_path / 'reserved'
    destination.mkdir()
    identity = destination.stat()
    existing = destination / 'Converted.mp4'

    def convert(path, output, profile):
        Path(output).write_bytes(b'verified output')
        existing.write_bytes(b'keep')

    monkeypatch.setattr(local_conversion, 'convert_local_video', convert)
    with pytest.raises(FileExistsError):
        local_conversion.convert_in_reserved_folder(str(source), str(destination), identity.st_dev, identity.st_ino)
    assert existing.read_bytes() == b'keep'
    assert source.read_bytes() == b'original'


def test_native_conversion_rejects_wrong_reservation_before_engine(tmp_path, monkeypatch):
    source = tmp_path / 'original.mov'
    source.write_bytes(b'original')
    monkeypatch.setattr(local_conversion, 'convert_local_video', lambda *args: pytest.fail('engine should not start'))
    with pytest.raises(ValueError, match='reserved output folder changed'):
        local_conversion.convert_in_reserved_folder(str(source), str(tmp_path), 0, 0)
