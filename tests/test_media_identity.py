import pytest

from morgan_media_downloader import downloader
from morgan_media_downloader.downloader import _media_from_info
from morgan_media_downloader.models import DownloadJob, DownloadOptions


@pytest.mark.parametrize("metadata,expected", [
    ({"extractor_key": "Youtube", "id": "AbCdEF123_-"}, "v1:youtube:AbCdEF123_-"),
    ({"ie_key": "Youtube", "id": "abCdEF123_-"}, "v1:youtube:abCdEF123_-"),
    ({"extractor": "youtube", "id": "AbCdEF123_-"}, "v1:youtube:AbCdEF123_-"),
    ({"ie_key": "Youtube", "id": "AbCdEF123_-", "extractor_key": "Generic"}, ""),
    ({"extractor_key": "YoutubePlaylist", "id": "AbCdEF123_-"}, ""),
    ({"extractor_key": "Generic", "id": "AbCdEF123_-"}, ""),
    ({"extractor_key": "Youtube", "id": "/AbCdEF123_"}, ""),
    ({"extractor_key": "Youtube", "id": 123}, ""),
    ({"extractor_key": "Youtube", "title": "AbCdEF123_-"}, ""),
])
def test_extracted_media_identity_is_namespaced_and_conservative(metadata, expected):
    item = _media_from_info(metadata, "album or search input")
    assert item.media_identity == expected


def test_identity_survives_job_round_trip_and_old_jobs_load_without_guessing():
    item = _media_from_info({"ie_key": "Youtube", "id": "AbCdEF123_-"},
                            "https://open.spotify.com/track/example")
    job = DownloadJob(item, DownloadOptions())
    payload = job.to_dict()
    assert DownloadJob.from_dict(payload).item.media_identity == "v1:youtube:AbCdEF123_-"
    del payload["item"]["media_identity"]
    assert DownloadJob.from_dict(payload).item.media_identity == ""


def test_playlist_keeps_video_identity_separate_from_collection(monkeypatch):
    class Fixture:
        def __init__(self, options):
            assert options["extract_flat"] == "in_playlist"

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def extract_info(self, target, download):
            assert not download
            return {"title": "Collection", "id": "playlist",
                    "entries": [{"title": "Same title", "ie_key": "Youtube", "id": "AbCdEF123_-"},
                                {"title": "Same title", "ie_key": "Youtube", "id": "abCdEF123_-"}]}

    monkeypatch.setattr(downloader, "_ydl_class", lambda: Fixture)
    items = downloader.analyse_target("https://www.youtube.com/playlist?list=fixture")
    assert [item.media_identity for item in items] == ["v1:youtube:AbCdEF123_-", "v1:youtube:abCdEF123_-"]
    assert [item.collection_title for item in items] == ["Collection", "Collection"]
