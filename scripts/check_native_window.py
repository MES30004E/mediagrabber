"""Check debug preview windows, optionally retaining a private local review."""
from __future__ import annotations

import os
import argparse
import hashlib
import json
from contextlib import closing, contextmanager, nullcontext
from http.server import BaseHTTPRequestHandler, HTTPServer
import plistlib
import re
import sqlite3
from pathlib import Path
import subprocess
import tempfile
from threading import Thread
import wave
from PIL import Image


def check_capture(path: Path, *, compact: bool = False) -> tuple[int, int, bytes]:
    try:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 24_000_000:
            raise ValueError("Expected a bounded regular image")
        with Image.open(path, formats=("PNG",)) as encoded:
            width, height = encoded.size
            if width > 5000 or height > 5000:
                raise ValueError("Unreasonable capture dimensions")
            encoded.verify()
        with Image.open(path, formats=("PNG",)) as decoded:
            # Compare composited pixels, not encoded PNG bytes or metadata.
            rgba = decoded.convert("RGBA")
            visible = Image.new("RGBA", rgba.size, "white")
            visible.alpha_composite(rgba)
            pixels = visible.convert("RGB")
    except (OSError, SyntaxError, ValueError, Image.DecompressionBombError) as error:
        raise ValueError(f"{path.name}: missing or invalid PNG") from error
    min_width, min_height = (690, 480) if compact else (850, 550)
    if width < min_width or height < min_height:
        raise ValueError(f"{path.name}: capture too small ({width}×{height})")
    if all(high - low < 12 for low, high in pixels.getextrema()):
        raise ValueError(f"{path.name}: capture appears blank")
    return width, height, hashlib.sha256(pixels.tobytes()).digest()


SCREENS = ("download", "library", "history")
THEMES = ("light", "dark")
SIZES = ("720x520", "900x650", "1180x820")
REQUIRED_NATIVE_CHECKS = {
    "NATIVE_WORKER hello/ping/shutdown passed",
    "NATIVE_LIBRARY synthetic PCM playback and seek passed (muted)",
    "NATIVE_HISTORY synthetic completed and interrupted records recovered",
    "NATIVE_HISTORY synthetic legacy download shown without granting file trust",
    "NATIVE_LIBRARY verified History output imported without copying",
    "NATIVE_LIBRARY embedded playback workspace verified",
    "NATIVE_DOWNLOAD populated preview rendered a bounded results page",
}
REQUIRED_CONVERSION_CHECKS = {
    "NATIVE_CONVERSION playable MP4 verified",
    "NATIVE_CONVERSION alternate audio and caption selection verified",
    "NATIVE_CONVERSION Library reference verified",
}
REQUIRED_DOWNLOAD_CHECK = "NATIVE_DOWNLOAD loopback media verified through packaged worker and History"
WORKSPACE_DOWNLOAD_CHECK = "NATIVE_DOWNLOAD workspace confirmed transfer retained in History"
WORKSPACE_HISTORY_CHECK = "NATIVE_HISTORY completed loopback transfer reached the mounted table"
WORKSPACE_PAGE_CHECK = "NATIVE_DOWNLOAD table page=200 total=240"
WORKSPACE_LIBRARY_RELINK_CHECK = "NATIVE_LIBRARY unavailable entry relinked without moving media"
WORKSPACE_HISTORY_REFRESH_CHECK = "NATIVE_HISTORY refresh followed selection and restored a valid page"
WORKSPACE_BATCH_CLEAR_CHECK = "NATIVE_BATCH cleared 2 completed rows and kept both outputs and History"
CONVERT_AVAILABILITY = {
    False: "NATIVE_CONVERT workspace unavailable",
    True: "NATIVE_CONVERT workspace available",
}

DOWNLOAD_FIXTURE_PATH = "/synthetic-download.mp4"
BATCH_FIXTURE_PATH = "/synthetic-batch-second.mp4"


@contextmanager
def serve_download_fixture(source: Path):
    """Serve one generated asset at two fixed paths, without exposing files."""
    payload = source.read_bytes()
    if not 0 < len(payload) < 2_000_000:
        raise ValueError("Expected a bounded synthetic download fixture")

    class FixtureHandler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def send_fixture(self, *, body):
            if (self.path not in (DOWNLOAD_FIXTURE_PATH, BATCH_FIXTURE_PATH)
                    or self.headers.get("Authorization") or self.headers.get("Cookie")):
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            if body:
                try:
                    self.wfile.write(payload)
                except (BrokenPipeError, ConnectionResetError):
                    pass  # The extractor can close after probing the headers.

        def do_HEAD(self):
            self.send_fixture(body=False)

        def do_GET(self):
            self.send_fixture(body=True)

    # Bound connection I/O so fixture teardown won't wait indefinitely for
    # a client that connects without completing its request.
    class BoundedFixtureServer(HTTPServer):
        def get_request(self):
            client, address = super().get_request()
            client.settimeout(3)
            return client, address

    with BoundedFixtureServer(("127.0.0.1", 0), FixtureHandler) as server:
        thread = Thread(target=lambda: server.serve_forever(poll_interval=0.1), daemon=True)
        thread.start()
        try:
            yield str(server.server_port)
        finally:
            server.shutdown()
            thread.join()


def verify_runtime(stdout: str, *, media_tools: bool, expected_revision: str | None = None,
                   require_download_workspace: bool = False) -> None:
    required = (REQUIRED_NATIVE_CHECKS | REQUIRED_CONVERSION_CHECKS | {REQUIRED_DOWNLOAD_CHECK}
                if media_tools else REQUIRED_NATIVE_CHECKS)
    lines = stdout.splitlines()
    for marker in sorted(required):
        if lines.count(marker) != 1:
            raise ValueError(f"Expected exactly one runtime result: {marker}")
    if not media_tools and any(marker in lines for marker in (
        REQUIRED_DOWNLOAD_CHECK, WORKSPACE_DOWNLOAD_CHECK, WORKSPACE_HISTORY_CHECK,
    )):
        raise ValueError("Analysis-only smoke reported a packaged download")
    if require_download_workspace and (not media_tools or lines.count(WORKSPACE_DOWNLOAD_CHECK) != 1):
        raise ValueError("Expected exactly one Download workspace completion")
    if require_download_workspace and lines.count(WORKSPACE_HISTORY_CHECK) != 1:
        raise ValueError("Expected exactly one completed transfer in the History table")
    if require_download_workspace and [line for line in lines if line.startswith("NATIVE_DOWNLOAD table ")] != [WORKSPACE_PAGE_CHECK]:
        raise ValueError("Expected exactly one mounted Download results page with 200 of 240 rows")
    if not media_tools and WORKSPACE_LIBRARY_RELINK_CHECK in lines:
        raise ValueError("Analysis-only smoke reported a signed-package Library relink")
    if require_download_workspace and lines.count(WORKSPACE_LIBRARY_RELINK_CHECK) != 1:
        raise ValueError("Expected exactly one mounted Library relink")
    if not media_tools and WORKSPACE_HISTORY_REFRESH_CHECK in lines:
        raise ValueError("Analysis-only smoke reported a signed-package History refresh")
    if require_download_workspace and lines.count(WORKSPACE_HISTORY_REFRESH_CHECK) != 1:
        raise ValueError("Expected exactly one mounted History refresh result")
    batch_markers = [line for line in lines if line.startswith("NATIVE_BATCH ")]
    if not media_tools and batch_markers:
        raise ValueError("Analysis-only smoke reported a signed-package batch")
    if require_download_workspace and batch_markers != [WORKSPACE_BATCH_CLEAR_CHECK]:
        raise ValueError("Expected exactly one mounted batch clear result")
    reported = [line for line in lines if line.startswith("NATIVE_CONVERT ")]
    if reported != [CONVERT_AVAILABILITY[media_tools]]:
        raise ValueError("The launched native app did not report the expected Convert workspace availability")
    if expected_revision is not None:
        revisions = [line for line in lines if line.startswith("NATIVE_BUILD ")]
        if revisions != [f"NATIVE_BUILD {expected_revision}"]:
            raise ValueError("The launched native app did not report the expected source revision")
        packaging = "embedded-worker" if media_tools else "none"
        modes = [line for line in lines if line.startswith("NATIVE_PACKAGING ")]
        if modes != [f"NATIVE_PACKAGING {packaging}"]:
            raise ValueError("The launched native app did not report the expected preview packaging")


def verify_captures(output: Path, *, media_tools: bool = False) -> None:
    screens = (*SCREENS, "convert", "batch") if media_tools else SCREENS
    expected = {f"{screen}-{theme}-{size}.png" for screen in screens for theme in THEMES for size in SIZES}
    if {path.name for path in output.iterdir()} != expected:
        raise ValueError(f"Expected exactly {len(expected)} native window captures")
    rendered = {}
    for name in sorted(expected):
        width, height, fingerprint = check_capture(output / name, compact=name.endswith("-720x520.png"))
        rendered[name] = (width, height, fingerprint)
        print(f"Verified {name}: {width}×{height} pixels")
    for size in SIZES:
        for screen in screens:
            if rendered[f"{screen}-light-{size}.png"] == rendered[f"{screen}-dark-{size}.png"]:
                raise ValueError(f"{screen} {size}: Light and Dark captures are identical")
        for theme in THEMES:
            if len({rendered[f"{screen}-{theme}-{size}.png"] for screen in screens}) != len(screens):
                raise ValueError(f"{theme} {size}: native workspace captures are not distinct")


def main(executable: str, *, media_tools: bool = False, require_download_workspace: bool = False,
         environment: dict[str, str] | None = None, cwd: Path | None = None) -> None:
    if require_download_workspace and not media_tools:
        raise ValueError("Download workspace completion requires the media-enabled bundle")
    base_environment = os.environ if environment is None else environment
    output = Path(base_environment["MEDIAGRABBER_SMOKE_OUTPUT"])
    if not output.is_absolute() or output.is_symlink() or not output.is_dir() or any(output.iterdir()):
        raise ValueError("Expected a fresh absolute capture directory")
    prepare_library_fixture(Path(base_environment["MEDIAGRABBER_SMOKE_STATE"]))
    env = {key: value for key, value in base_environment.items() if not key.startswith("MEDIAGRABBER_DEV_")}
    expected_revision = env.get("GITHUB_SHA")
    if expected_revision is not None and re.fullmatch(r"[0-9a-f]{40}", expected_revision) is None:
        raise ValueError("Expected a full lowercase source revision from hosted CI")
    if media_tools:
        verify_media_tools(Path(executable).parent, Path(env["MEDIAGRABBER_SMOKE_STATE"]))
    source = Path(env["MEDIAGRABBER_SMOKE_STATE"]) / "Synthetic Conversion Result" / "Converted.mp4"
    env.pop("MEDIAGRABBER_SMOKE_DOWNLOAD_PORT", None)
    with serve_download_fixture(source) if media_tools else nullcontext() as port:
        if port is not None:
            env["MEDIAGRABBER_SMOKE_DOWNLOAD_PORT"] = port
        workdir = {} if cwd is None else {"cwd": cwd}
        result = subprocess.run([executable, "--native-window-smoke"], env=env, timeout=145 if media_tools else 60,
                                stdout=subprocess.PIPE, text=True, **workdir)
    # Retain only the app's known diagnostic strata, never arbitrary stdout.
    safe_results = REQUIRED_NATIVE_CHECKS | REQUIRED_CONVERSION_CHECKS | {
        REQUIRED_DOWNLOAD_CHECK, WORKSPACE_DOWNLOAD_CHECK, WORKSPACE_HISTORY_CHECK, WORKSPACE_PAGE_CHECK,
        WORKSPACE_LIBRARY_RELINK_CHECK, WORKSPACE_HISTORY_REFRESH_CHECK, WORKSPACE_BATCH_CLEAR_CHECK,
        *CONVERT_AVAILABILITY.values(),
    }
    for line in result.stdout.splitlines():
        if line in safe_results or line.startswith(
            ("NATIVE_WINDOW ", "NATIVE_LAYOUT ", "NATIVE_APPEARANCE ")
        ) or line in {"NATIVE_PACKAGING none", "NATIVE_PACKAGING embedded-worker"} or (
            expected_revision is not None and line == f"NATIVE_BUILD {expected_revision}"
        ):
            print(line)
    result.check_returncode()
    verify_runtime(result.stdout, media_tools=media_tools, expected_revision=expected_revision,
                   require_download_workspace=require_download_workspace)
    verify_captures(output, media_tools=media_tools)


def run_private_review(bundle: Path, output: Path, revision: str) -> None:
    """Review a trusted, staged debug preview; never builds or installs it."""
    if re.fullmatch(r"[0-9a-f]{40}", revision) is None:
        raise ValueError("Expected a full lowercase source revision")
    if bundle.name != "MediaGrabber.app" or bundle.is_symlink() or not bundle.is_dir():
        raise ValueError("Choose a trusted staged MediaGrabber.app")
    bundle = bundle.resolve(strict=True)
    output = output.absolute()
    if output.exists() or output.is_symlink():
        raise ValueError("Choose a new review output directory")
    output = output.parent.resolve(strict=True) / output.name
    if output.is_relative_to(bundle):
        raise ValueError("Review output must be outside the preview bundle")
    plist = bundle / "Contents/Info.plist"
    executable = bundle / "Contents/MacOS/MediaGrabber"
    worker = executable.with_name("MediaGrabberWorker")
    if any(path.resolve() != path or not path.is_file() for path in (plist, executable, worker)):
        raise ValueError("Expected direct application files inside the preview bundle")
    if plist.stat().st_size > 65_536 or not all(os.access(path, os.X_OK) for path in (executable, worker)):
        raise ValueError("Preview bundle metadata or executables are invalid")
    with plist.open("rb") as stream:
        info = plistlib.loads(stream.read(65_537))
    if not isinstance(info, dict) or any(info.get(key) != expected for key, expected in {
        "CFBundleIdentifier": "com.mediagrabber.preview", "CFBundleExecutable": "MediaGrabber",
        "MediaGrabberBuildPurpose": "development-preview", "MediaGrabberSourceRevision": revision,
    }.items()):
        raise ValueError("Preview build purpose, entry point or source revision does not match")
    packaging = info.get("MediaGrabberMediaPackaging")
    if packaging not in ("none", "embedded-worker"):
        raise ValueError("Unsupported visual review packaging")
    media_tools = packaging == "embedded-worker"
    with tempfile.TemporaryDirectory(prefix="mediagrabber-private-review-") as temporary:
        root = Path(temporary).resolve(strict=True)
        home, state, captures, scratch = (root / name for name in ("home", "state", "captures", "tmp"))
        for path in (home, state, captures, scratch):
            path.mkdir(mode=0o700)
        environment = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "PATH": "/usr/bin:/bin",
                       "TMPDIR": str(scratch), "GITHUB_SHA": revision,
                       "MEDIAGRABBER_SMOKE_OUTPUT": str(captures), "MEDIAGRABBER_SMOKE_STATE": str(state)}
        main(str(executable), media_tools=media_tools, require_download_workspace=media_tools,
             environment=environment, cwd=home)
        output.mkdir(mode=0o700)
        if output.stat().st_mode & 0o077:
            output.rmdir()
            raise ValueError("Review output must support private directory permissions")
        images = sorted(captures.iterdir())
        frames = []
        for image in images:
            data = image.read_bytes()
            with (output / image.name).open("xb") as destination:
                destination.write(data)
            frames.append({"file": image.name, "sha256": hashlib.sha256(data).hexdigest()})
        report = {"source_revision": revision, "packaging": packaging, "capture_count": len(images),
                  "human_review_completed": False, "frames": frames}
        with (output / "review.json").open("x") as stream:
            json.dump(report, stream, indent=2)
            stream.write("\n")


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


def verify_media_tools(binaries: Path, state: Path) -> None:
    env = {"PATH": "/usr/bin:/bin", "HOME": str(state)}
    worker = binaries / "MediaGrabberWorker"
    if worker.is_symlink() or not worker.is_file():
        raise ValueError("Expected a direct worker inside the native bundle")
    report = subprocess.run([str(worker), "--check-bundled-media-tools"], cwd=state,
                            env=dict(env, MEDIAGRABBER_BUNDLE_PROBE="1", MEDIAGRABBER_BUNDLE_MEDIA_SAMPLE="1",
                                     MEDIAGRABBER_BUNDLE_CONVERSION_SAMPLE="1", MEDIAGRABBER_REQUIRE_EMBEDDED_MEDIA="1"),
                            check=True, timeout=60, capture_output=True, text=True)
    if json.loads(report.stdout) != {"ffmpeg": True, "ffprobe": True, "aac": True, "conversion_fixture": True}:
        raise ValueError("The frozen worker did not qualify its bundled media tools")
    print("NATIVE_MEDIA bundled ffmpeg AAC encode and ffprobe verification passed")
    source = state / "Synthetic Conversion Input.mkv"
    quicktime = verify_conversion(worker, env, source, state / "Synthetic Conversion Result")
    verify_conversion(worker, env, source, state / "Synthetic HEVC Result", preset="small-file")
    verify_conversion(worker, env, quicktime, state / "Synthetic Remux Result", preset="remux")
    verify_conversion(worker, env, source, state / "Synthetic Rejected Remux", preset="remux", expected_status=3)


def verify_conversion(worker: Path, env: dict[str, str], source: Path, destination: Path, *,
                      preset: str | None = None, expected_status: int = 0) -> Path:
    before = source.read_bytes()
    destination.mkdir(mode=0o700)
    identity = destination.stat()
    command = [str(worker), "--convert-local", str(source), str(destination), str(identity.st_dev), str(identity.st_ino)]
    if preset is not None:
        command.append(preset)
    # Read at most 100 bytes. The worker emits no more than 99 increasing
    # percentage values, and stdin must stay open until the worker settles.
    with subprocess.Popen(command, cwd=destination.parent, env=dict(env, MEDIAGRABBER_LOCAL_CONVERSION="1"),
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as conversion:
        try:
            status = conversion.wait(timeout=45)
        except subprocess.TimeoutExpired:
            conversion.stdin.close()
            try:
                conversion.wait(timeout=5)
            except subprocess.TimeoutExpired:
                conversion.kill()
            raise
        progress = list(conversion.stdout.read(100))
    output = destination / "Converted.mp4"
    if source.read_bytes() != before:
        raise ValueError("The frozen worker changed its input")
    if status != expected_status:
        raise ValueError(f"The frozen worker returned status {status}, expected {expected_status}")
    if expected_status == 3:
        if list(destination.iterdir()) or progress != [5]:
            raise ValueError("The frozen worker did not reject incompatible stream copy before writing")
        print("NATIVE_MEDIA frozen worker rejected incompatible remux without publishing a file")
        return output
    if (list(destination.iterdir()) != [output] or output.is_symlink() or
            not output.is_file() or output.stat().st_size <= 0):
        raise ValueError(f"The frozen worker did not publish a verified conversion copy (status {status})")
    if not progress or progress != sorted(set(progress)) or progress[0] != 5 or progress[-1] != 94:
        raise ValueError("The frozen worker did not report valid conversion progress")
    print(f"NATIVE_MEDIA frozen worker verified {preset or 'quicktime'} output and preserved its input")
    return output


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", help="Executable for hosted smoke, or trusted .app for private review")
    parser.add_argument("--media-tools", action="store_true")
    parser.add_argument("--require-download-workspace", action="store_true")
    parser.add_argument("--review-output", type=Path, help="New private output directory for local visual review")
    parser.add_argument("--expected-revision", help="Full source revision of the trusted preview")
    args = parser.parse_args()
    if (args.review_output is None) != (args.expected_revision is None):
        parser.error("--review-output and --expected-revision must be supplied together")
    if args.review_output is not None:
        if args.media_tools or args.require_download_workspace:
            parser.error("Private review reads packaging from the preview bundle")
        run_private_review(Path(args.executable), args.review_output, args.expected_revision)
    else:
        main(args.executable, media_tools=args.media_tools, require_download_workspace=args.require_download_workspace)
