from pathlib import Path
import os
import subprocess
import sys

import pytest

from morgan_media_downloader.archive_lease import claim_archive_identity


KEY = "v1:youtube:abcdefghijk"


@pytest.mark.parametrize("key,distinct", [
    (KEY, "v1:youtube:Abcdefghijk"),
    ("v1:vimeo:12345678901", "v1:youtube:12345678901"),
    ("v1:dailymotion:kAb1Cd", "v1:dailymotion:kab1Cd"),
])
def test_archive_lease_contends_across_processes_and_reuses_the_same_inode(tmp_path, key, distinct):
    db = tmp_path / "downloads.sqlite3"
    holder = claim_archive_identity(db, key)
    assert holder is not None
    path = tmp_path / ".archive-leases-v1" / key.encode("ascii").hex()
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
        assert attempt(key) == 10
        assert attempt(distinct) == 0
    finally:
        holder.close()
    assert attempt(key) == 0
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


def test_archive_lease_is_released_when_the_owning_process_dies(tmp_path):
    db = tmp_path / "downloads.sqlite3"
    script = (
        "from pathlib import Path; import sys; "
        "from morgan_media_downloader.archive_lease import claim_archive_identity; "
        "lease = claim_archive_identity(Path(sys.argv[1]), sys.argv[2]); "
        "assert lease is not None; print('owned', flush=True); sys.stdin.read()"
    )
    env = dict(os.environ, PYTHONPATH=str(Path(__file__).resolve().parents[1] / "src"))
    with subprocess.Popen([sys.executable, "-c", script, str(db), KEY], env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        import select
        try:
            assert select.select([proc.stdout], [], [], 5)[0]
            assert proc.stdout.readline() == b"owned\n"
            assert claim_archive_identity(db, KEY) is None
        finally:
            proc.kill()
            proc.wait(timeout=5)
    lease = claim_archive_identity(db, KEY)
    assert lease is not None
    lease.close()
