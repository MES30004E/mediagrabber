#!/bin/zsh
# Build an ad-hoc-signed MediaGrabber.app on this Mac with the Command Line
# Tools only: no Xcode, licence prompt, admin rights, download or installation.
# Usage: scripts/build_local_preview.sh [release|debug] [output-directory]
set -euo pipefail
cd "${0:A:h}/.."
root="$PWD"
configuration="${1:-release}"
output="${2:-$root/dist}"
[[ "$configuration" == release || "$configuration" == debug ]] || { print -u2 "Use release or debug"; exit 2; }

# Release builds on GitHub set these; a local build needs none of them.
export DEVELOPER_DIR="${MEDIAGRABBER_DEVELOPER_DIR:-/Library/Developer/CommandLineTools}"
# The macOS 27 SDK needs a SwiftUI macro plugin that only Xcode ships.
export SDKROOT="${MEDIAGRABBER_SDK:-$DEVELOPER_DIR/SDKs/MacOSX26.5.sdk}"
python="${MEDIAGRABBER_PYTHON:-$root/.venv/bin/python}"
purpose="${MEDIAGRABBER_PURPOSE:-development-preview}"
media="${MEDIAGRABBER_MEDIA_STAGE:-}"
update_key="${MEDIAGRABBER_UPDATE_KEY:-$root/resources/update-public-key.txt}"
node="${MEDIAGRABBER_NODE:-$(whence -p node)}"
node="${node:A}"
node_license="${MEDIAGRABBER_NODE_LICENSE:-${node:h:h}/LICENSE}"
provider="$root/bgutil-ytdlp-pot-provider"
for required in "$SDKROOT" "$python" "$node" "$node_license" "${media:-$root/resources}/bin/ffmpeg" "${media:-$root/resources}/bin/ffprobe" "$provider/LICENSE"; do
  [[ -e "$required" ]] || { print -u2 "Missing: $required"; exit 1; }
done

cache="${MEDIAGRABBER_BUILD_CACHE:-${TMPDIR:-/tmp}/mediagrabber-swift-build}"
work="$(mktemp -d "${TMPDIR:-/tmp}/mediagrabber-package.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$output" "$work/media/bin" "$work/media/licenses/media"

swift=(xcrun swift build --package-path "$root/swift" --scratch-path "$cache" --sdk "$SDKROOT" -c "$configuration" --product MediaGrabber)
"${swift[@]}"
executable="$("${swift[@]}" --show-bin-path)/MediaGrabber"

if [[ -z "$media" ]]; then
media="$work/media"
cp "$root/resources/bin/ffmpeg" "$root/resources/bin/ffprobe" "$work/media/bin/"
"$python" -B - "$work/media" <<'PY'
import hashlib, json, subprocess, sys
from pathlib import Path
stage = Path(sys.argv[1])
version = subprocess.run([stage / "bin/ffmpeg", "-hide_banner", "-version"], capture_output=True, text=True, check=True).stdout
(stage / "licenses/media/LOCAL_BUILD.txt").write_text(
    "Local development copy of prebuilt GPL FFmpeg tools. Not for redistribution.\n\n" + version)
(stage / "media-build.json").write_text(json.dumps({
    "schema": 1, "origin": "local development copy, not a verified source build", "ffmpeg_version": version.split()[2],
    "binaries": {name: {"sha256": hashlib.sha256((stage / "bin" / name).read_bytes()).hexdigest()}
                 for name in ("ffmpeg", "ffprobe")}}, indent=2) + "\n")
PY
fi

freeze=("$python" -m PyInstaller --noconfirm --clean --onefile --console --log-level WARN --paths "$root/src")
PYINSTALLER_CONFIG_DIR="$work/host-config" "${freeze[@]}" --name MediaGrabberCompanionHost \
  --exclude-module PySide6 --exclude-module yt_dlp \
  --distpath "$work/host" --workpath "$work/host-work" --specpath "$work/host-work" "$root/native_host_launcher.py" & host=$!
PYINSTALLER_CONFIG_DIR="$work/worker-config" "${freeze[@]}" --name MediaGrabberWorker --collect-all yt_dlp \
  --add-data "$provider/plugin/yt_dlp_plugins:provider_plugin/yt_dlp_plugins" \
  --add-binary "$media/bin/ffmpeg:bin" --add-binary "$media/bin/ffprobe:bin" --add-binary "$node:bin" \
  --distpath "$work/worker" --workpath "$work/worker-work" --specpath "$work/worker-work" "$root/backend_worker_launcher.py" & worker=$!
wait $host
wait $worker

revision=()
if [[ -z "$(git status --porcelain -- swift src companion resources backend_worker_launcher.py native_host_launcher.py)" ]]; then
  revision=(--source-revision "$(git rev-parse HEAD)")
fi
key=()
[[ -f "$update_key" ]] && key=(--update-key "$update_key")
bundle="$("$python" -B scripts/stage_native_preview.py "$executable" resources/AppIcon.icns "$work" \
  --media-stage "$media" --media-in-worker --provider-license "$provider/LICENSE" "${revision[@]}" "${key[@]}" --purpose "$purpose" \
  --companion-host "$work/host/MediaGrabberCompanionHost" --companion-extension "$root/companion/chrome")"
install -m 644 "$node_license" "$bundle/Contents/Resources/licenses/NODE_LICENSE"
install -m 755 "$work/worker/MediaGrabberWorker" "$bundle/Contents/MacOS/MediaGrabberWorker"
codesign --force --sign - "$bundle"
codesign --verify --deep --strict "$bundle"

# Replace only an earlier development preview, never another app.
target="$output/MediaGrabber.app"
if [[ -e "$target" ]]; then
  existing="$(/usr/libexec/PlistBuddy -c 'Print :MediaGrabberBuildPurpose' "$target/Contents/Info.plist" 2>/dev/null || true)"
  [[ "$existing" == development-preview ]] || { print -u2 "Refusing to replace $target"; exit 1; }
  mv "$target" "$work/previous.app"
fi
ditto "$bundle" "$target"
codesign --verify --deep --strict "$target"
print "$target"
