"""Frozen Companion entry point; registration uses only an exit status."""
import sys

from morgan_media_downloader.youtube_companion.native_host import main

if sys.argv[1:] == ["--register-native-companion"]:
    from morgan_media_downloader.youtube_companion.setup import register_native_companion
    raise SystemExit(register_native_companion())

if sys.argv[1:2] == ["--native-capture"]:
    from morgan_media_downloader.youtube_companion.capture_commands import main as capture_main
    raise SystemExit(capture_main(sys.argv[2:]))

raise SystemExit(main())
