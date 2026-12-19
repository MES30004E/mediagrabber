"""Console entry point for the native app's isolated JSONL worker."""
from morgan_media_downloader.backend.worker import main


if __name__ == "__main__":
    raise SystemExit(main())
