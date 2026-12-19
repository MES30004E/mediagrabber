from pathlib import Path
import os
import subprocess
import sys

import pytest

from morgan_media_downloader.archive_lease import claim_archive_identity


KEY = "v1:youtube:abcdefghijk"


def test_archive_lease_contends_across_processes_and_reuses_the_same_inode(tmp_path):
    db = tmp_path / "downloads.sqlite3"
    holder = claim_archive_identity(db, KEY)
    assert holder is not None
    path = tmp_path / ".archive-leases-v1" / KEY.encode("ascii").hex()
    inode = path.stat().st_ino
    script = (
        "from pathlib import Path; import sys; "
        "from morgan_media_downloader.archive_lease import claim_archive_identity; "
        "lease = claim_archive_identity(Path(sys.argv[1]), sys.argv[2]); "
        "raise SystemExit(10 if lease is None else 0)"
    )

    def attempt(key):
        env = dict(os.environ, PYTHONPATH=str(Path(__file__).resolve().parents[1] / "src"))
        return subprocess.run([sys.executable, "-c", script, str(db), key], env=env, timeout=5).returncode

    try:
        assert attempt(KEY) == 10
        assert attempt("v1:youtube:Abcdefghijk") == 0
    finally:
        holder.close()
    assert attempt(KEY) == 0
    assert path.stat().st_ino == inode
    assert not db.exists()


@pytest.mark.parametrize("target", ["folder", "leaf"])
def test_archive_lease_rejects_symlink_targets(tmp_path, target):
    db = tmp_path / "downloads.sqlite3"
    folder = tmp_path / ".archive-leases-v1"
    other = tmp_path / "other"
    if target == "folder":
        other.mkdir()
        folder.symlink_to(other, target_is_directory=True)
    else:
        other.touch()
        folder.mkdir()
        (folder / KEY.encode("ascii").hex()).symlink_to(other)
    with pytest.raises(OSError):
        claim_archive_identity(db, KEY)
    assert not db.exists()
