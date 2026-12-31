"""Console entry point for the native app's isolated JSONL worker."""
import errno
import json
import os
from pathlib import Path
import sys
import subprocess
from threading import Event, Thread

from morgan_media_downloader.backend.worker import main
from morgan_media_downloader.backend.local_conversion import ReservationChanged, convert_in_reserved_folder
from morgan_media_downloader.local_converter import ConversionCancelled, InvalidConversionPlan
from morgan_media_downloader.paths import bundle_root, find_binary


def report_bundled_javascript() -> int:
    """Exercise the frozen worker's embedded player runtime without network I/O."""
    root = bundle_root()
    node = root / "bin" / "node"
    frozen = getattr(sys, "frozen", False)
    available = False
    if frozen and node.is_file() and not node.is_symlink() and os.access(node, os.X_OK):
        try:
            version = subprocess.run([str(node), "--version"], capture_output=True, text=True, timeout=5,
                                     check=True, env={"PATH": "/usr/bin:/bin"}).stdout.strip()
            available = version == "v24.22.0"
        except (OSError, subprocess.SubprocessError, UnicodeError):
            pass
    assets = False
    if frozen:
        try:
            from yt_dlp_ejs.yt import solver

            # Use the same package resource readers as yt-dlp. A host Python
            # installation must not satisfy a missing frozen dependency.
            solver_path = root / "yt_dlp_ejs/yt/solver"
            assets = (Path(solver.__file__).parent == solver_path
                      and bool(solver.core().strip()) and bool(solver.lib().strip()))
        except (ImportError, OSError, UnicodeError):
            pass
    print(json.dumps({"node": available, "solver_assets": assets}))
    return 0 if available and assets else 1


def report_media_tools() -> int:
    """Offline packaging probe; do not print any filesystem paths."""
    host = Path(sys.executable).resolve().parent
    packaged = bundle_root() / "bin"
    embedded_only = os.environ.get("MEDIAGRABBER_REQUIRE_EMBEDDED_MEDIA") == "1"
    approved = {packaged} if embedded_only else {host, packaged}
    result = {}
    tools = {}
    for name in ("ffmpeg", "ffprobe"):
        found = find_binary(name)
        result[name] = bool(found and Path(found).parent in approved and not Path(found).is_symlink())
        if result[name]: tools[name] = found
    if os.environ.get("MEDIAGRABBER_BUNDLE_MEDIA_SAMPLE") == "1":
        result["aac"] = bool(all(result.values()) and _verify_aac(tools))
    if os.environ.get("MEDIAGRABBER_BUNDLE_CONVERSION_SAMPLE") == "1":
        result["conversion_fixture"] = bool(all(result.values()) and _make_conversion_fixture(tools["ffmpeg"]))
    print(json.dumps(result, sort_keys=True))
    return 0 if all(result.values()) else 1


def _verify_aac(tools: dict[str, str]) -> bool:
    source = Path("Synthetic Library Fixture.wav")
    output = Path("Synthetic media probe.m4a")
    if not source.is_file() or source.is_symlink() or output.exists() or output.is_symlink():
        return False
    try:
        subprocess.run([tools["ffmpeg"], "-nostdin", "-v", "error", "-n", "-i", str(source), "-c:a", "aac", str(output)],
                       capture_output=True, check=True, timeout=30)
        probe = subprocess.run([tools["ffprobe"], "-v", "error", "-select_streams", "a:0", "-show_entries",
                                "stream=codec_name", "-of", "csv=p=0", str(output)],
                               capture_output=True, text=True, check=True, timeout=15)
        return probe.stdout.strip() == "aac"
    except (OSError, subprocess.SubprocessError):
        return False


def _make_conversion_fixture(ffmpeg: str) -> bool:
    output = Path("Synthetic Conversion Input.mkv")
    try:
        with Path("Synthetic Conversion Captions.srt").open("x", encoding="utf-8") as captions:
            captions.write("1\n00:00:00,000 --> 00:00:00,800\nSynthetic caption\n")
        subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-n", "-f", "lavfi", "-i",
                        "testsrc2=size=96x64:rate=10", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                        "-f", "lavfi", "-i", "sine=frequency=660:sample_rate=48000",
                        "-i", "Synthetic Conversion Captions.srt", "-t", "1",
                        "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s",
                        "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=fra",
                        "-metadata:s:s:0", "language=eng", "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "srt", str(output)],
                       capture_output=True, check=True, timeout=30)
        return output.is_file() and not output.is_symlink()
    except (OSError, subprocess.SubprocessError):
        return False


def conversion_progress():
    """Report up to 99 single-byte percentage updates; never emit paths."""
    last = 0

    def report(event: dict[str, object]) -> None:
        nonlocal last
        percent = event.get("progress")
        if type(percent) is int and last < percent < 100:
            last = percent
            try:
                os.write(1, bytes([percent]))
            except OSError:
                pass  # The owner may close this optional channel while stopping.

    return report


if __name__ == "__main__":
    if sys.argv[1:] == ["--check-bundled-javascript"] and os.environ.get("MEDIAGRABBER_BUNDLE_PROBE") == "1":
        raise SystemExit(report_bundled_javascript())
    if sys.argv[1:] == ["--check-bundled-media-tools"] and os.environ.get("MEDIAGRABBER_BUNDLE_PROBE") == "1":
        raise SystemExit(report_media_tools())
    if len(sys.argv) in (6, 7, 9, 10) and sys.argv[1] == "--convert-local" and os.environ.get("MEDIAGRABBER_LOCAL_CONVERSION") == "1":
        cancelled = Event()

        def watch_owner():
            # The owner keeps the pipe open without writing. EOF means cancel
            # (including when the app exits). FFmpeg never inherits this stdin.
            try:
                os.read(0, 1)
            except OSError:
                pass
            finally:
                cancelled.set()

        Thread(target=watch_owner, daemon=True).start()
        try:
            overrides = dict(zip(("preset", "resolution", "subtitles", "output_name"), sys.argv[6:]))
            convert_in_reserved_folder(sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]),
                                       cancelled=cancelled, progress=conversion_progress(), **overrides)
        except ConversionCancelled:
            raise SystemExit(2) from None
        except InvalidConversionPlan:
            raise SystemExit(3) from None
        except FileExistsError:
            raise SystemExit(4) from None
        except ReservationChanged:
            raise SystemExit(6) from None
        except OSError as error:
            raise SystemExit(5 if error.errno in {errno.ENOSPC, errno.EDQUOT} else 1) from None
        except Exception:
            # Paths and media metadata must not spill into captured logs.
            raise SystemExit(1) from None
        raise SystemExit(0)
    if len(sys.argv) >= 4 and sys.argv[1] == "--app-update" and os.environ.get("MEDIAGRABBER_APP_UPDATE") == "1":
        from morgan_media_downloader.native_app_update import main as app_update

        raise SystemExit(app_update(sys.argv[2:]))
    raise SystemExit(main())
