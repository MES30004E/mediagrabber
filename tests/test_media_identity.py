import pytest

from morgan_media_downloader import downloader
from morgan_media_downloader.downloader import _media_from_info
from morgan_media_downloader.backend.adapters import media_payload
from morgan_media_downloader.media_identity import identity_from_extraction, verified_media_key
from morgan_media_downloader.models import DownloadJob, DownloadOptions


@pytest.mark.parametrize("metadata,expected", [
    ({"extractor_key": "Youtube", "id": "AbCdEF123_-"}, "v1:youtube:AbCdEF123_-"),
    ({"ie_key": "Youtube", "id": "abCdEF123_-"}, "v1:youtube:abCdEF123_-"),
    ({"extractor": "youtube", "id": "AbCdEF123_-"}, "v1:youtube:AbCdEF123_-"),
    ({"extractor_key": "Vimeo", "extractor": "vimeo", "id": "123456789"}, "v1:vimeo:123456789"),
    ({"ie_key": "Vimeo", "id": "123456789"}, "v1:vimeo:123456789"),
    ({"extractor_key": "Dailymotion", "extractor": "dailymotion", "id": "kAb1Cd2Ef3"}, "v1:dailymotion:kAb1Cd2Ef3"),
    ({"ie_key": "Dailymotion", "id": "xabc123"}, "v1:dailymotion:xabc123"),
    ({"extractor_key": "DailymotionPlaylist", "id": "xabc123"}, ""),
    ({"extractor_key": "Vimeo", "ie_key": "Dailymotion", "id": "123456789"}, ""),
    ({"extractor_key": "Vimeo", "id": "0"}, ""),
    ({"extractor_key": "Vimeo", "id": "0123456789"}, ""),
    ({"extractor_key": "Vimeo", "id": "123456789012345678901"}, ""),
    ({"extractor_key": "Vimeo", "id": "123456789/abcdef1234"}, ""),
    ({"extractor_key": "Dailymotion", "id": "xabc123_private"}, ""),
    ({"extractor_key": "Dailymotion", "id": "x" + "a" * 48}, ""),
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


@pytest.mark.parametrize("key", ["v1:vimeo:123456789", "v1:dailymotion:kAb1Cd2Ef3"])
def test_verified_multisite_identity_crosses_analysis_wire_without_normalizing_id(key):
    from uuid import uuid4
    from morgan_media_downloader.models import MediaItem
    item = MediaItem("https://example.test/fixture", "Same title", media_identity=key)
    assert verified_media_key(key) == key
    assert media_payload(item, str(uuid4()))["media_identity"] == key


@pytest.mark.parametrize("key", ["v1:vimeo:١٢٣", "v1:vimeo:0123", "v1:vimeo:123\n",
    "v1:dailymotion:kA/b", "v1:dailymotion:other123", "v1:dailymotion:x", "v1:Vimeo:123", "v1:generic:123"])
def test_multisite_wire_never_accepts_arbitrary_urls_or_noncanonical_keys(key):
    assert verified_media_key(key) is None


@pytest.mark.parametrize("kind", ["playlist", "multi_video"])
def test_container_metadata_cannot_create_a_video_identity(kind):
    assert identity_from_extraction({"extractor_key": "Vimeo", "id": "123456789", "_type": kind}) == ""


def test_entries_without_a_container_type_still_do_not_identify_a_video():
    assert identity_from_extraction({"extractor_key": "Vimeo", "id": "123456789", "entries": []}) == ""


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
                                {"title": "Same title", "ie_key": "Youtube", "id": "abCdEF123_-"},
                                {"title": "Same title", "ie_key": "Vimeo", "id": "123456789"}]}

    monkeypatch.setattr(downloader, "_ydl_class", lambda: Fixture)
    items = downloader.analyse_target("https://www.youtube.com/playlist?list=fixture")
    assert [item.media_identity for item in items] == ["v1:youtube:AbCdEF123_-", "v1:youtube:abCdEF123_-",
                                                       "v1:vimeo:123456789"]
    assert [item.collection_title for item in items] == ["Collection"] * 3
