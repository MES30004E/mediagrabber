"""Frozen Companion entry point; registration uses only an exit status."""
import sys

from morgan_media_downloader.youtube_companion.native_host import main

if sys.argv[1:] == ["--register-native-companion"]:
    from morgan_media_downloader.youtube_companion.setup import register_native_companion
    raise SystemExit(register_native_companion())

raise SystemExit(main())
