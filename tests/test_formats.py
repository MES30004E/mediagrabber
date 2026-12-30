import pytest

from morgan_media_downloader.formats import build_ydl_options, format_selector, resolve_available_format
from morgan_media_downloader.job_diagnostics import classify_failure
from morgan_media_downloader.models import DownloadOptions


def test_video_quality_selector_caps_height():
    assert "height<=1080" in format_selector("1080p", "Original/best audio")


def test_audio_selection_and_conversion():
    options = DownloadOptions(audio_format="MP3", audio_bitrate="320 kbps", download_dir="/tmp")
    result = build_ydl_options(options)
    assert result["format"] == "bestaudio/best"
    assert result["postprocessors"][0]["preferredcodec"] == "mp3"
    assert result["postprocessors"][0]["preferredquality"] == "320"


def test_proxy_is_passed_to_yt_dlp():
    options = DownloadOptions(download_dir="/tmp")
    assert build_ydl_options(options, "socks5h://127.0.0.1:9150")["proxy"].startswith("socks5h://")


def test_available_formats_are_inspected_and_best_mp4_pair_is_selected():
    formats = [
        {"format_id": "v720", "url": "u", "height": 720, "fps": 30, "tbr": 1000, "ext": "mp4", "vcodec": "avc1", "acodec": "none"},
        {"format_id": "v1080", "url": "u", "height": 1080, "fps": 30, "tbr": 2000, "ext": "mp4", "vcodec": "avc1", "acodec": "none"},
        {"format_id": "a", "url": "u", "abr": 128, "ext": "m4a", "vcodec": "none", "acodec": "aac"},
    ]
    assert resolve_available_format(formats, "Best", "MP4", "Original/best audio") == ('best*[format_id="v1080"]+best*[format_id="a"]', [])


def test_missing_quality_uses_highest_lower_and_reports_warning():
    formats = [
        {"format_id": "v", "url": "u", "height": 720, "tbr": 1, "ext": "webm", "vcodec": "vp9", "acodec": "none"},
        {"format_id": "a", "url": "u", "abr": 1, "ext": "webm", "vcodec": "none", "acodec": "opus"},
    ]
    selector, warnings = resolve_available_format(formats, "1080p", "MP4", "Original/best audio")
    assert selector == 'best*[format_id="v"]+best*[format_id="a"]'
    assert "1080p unavailable. Using 720p." in warnings
    assert any("MP4 streams were unavailable" in warning for warning in warnings)


def test_real_thumbnail_and_subtitle_postprocessors_are_configured():
    options = DownloadOptions(download_dir="/tmp", embed_thumbnail=True, embed_subtitles=True,
                              write_subtitles=False, subtitle_language="en,zh-Hans",
                              subtitle_source="Normal + automatic captions")
    result = build_ydl_options(options)
    keys = [processor["key"] for processor in result["postprocessors"]]
    assert "EmbedThumbnail" in keys and "FFmpegEmbedSubtitle" in keys
    assert result["writethumbnail"] and result["writesubtitles"] and result["writeautomaticsub"]
    assert result["subtitleslangs"] == ["en", "zh-Hans"]
    assert not result["keep_subs"]


def test_html5_direct_format_with_unknown_codecs_is_playable():
    formats = [{"format_id": "0", "url": "https://media.test/video.mp4", "protocol": "https",
                "ext": "mp4", "vcodec": None, "acodec": None}]
    assert resolve_available_format(formats, "Best", "Auto", "Original/best audio") == ('best*[format_id="0"]', [])


def test_automatic_captions_only_is_independent_from_normal_subtitles():
    options = DownloadOptions(download_dir="/tmp", embed_subtitles=True,
                              subtitle_source="Automatic captions only")
    result = build_ydl_options(options)
    assert not result["writesubtitles"] and result["writeautomaticsub"]


def test_quicktime_profile_prefers_h264_aac_before_higher_ranked_vp9_opus():
    formats = [
        {"format_id": "vp9", "url": "u", "height": 1080, "tbr": 3000, "ext": "webm", "vcodec": "vp9", "acodec": "none"},
        {"format_id": "h264", "url": "u", "height": 1080, "tbr": 2200, "ext": "mp4", "vcodec": "avc1.640028", "acodec": "none"},
        {"format_id": "opus", "url": "u", "abr": 160, "ext": "webm", "vcodec": "none", "acodec": "opus"},
        {"format_id": "aac", "url": "u", "abr": 128, "ext": "m4a", "vcodec": "none", "acodec": "mp4a.40.2"},
    ]
    assert resolve_available_format(
        formats, "Best", "Auto", "Original/best audio", "macOS / QuickTime")[0] == 'best*[format_id="h264"]+best*[format_id="aac"]'
    assert resolve_available_format(
        formats, "Best", "Auto", "Original/best audio", "Original / Best Available")[0] == 'best*[format_id="vp9"]+best*[format_id="opus"]'


def test_quicktime_profile_sets_mp4_merge_output():
    options = DownloadOptions(download_dir="/tmp", compatibility="macOS / QuickTime", container="Auto")
    assert build_ydl_options(options)["merge_output_format"] == "mp4"


def test_explicit_audio_language_excludes_video_with_unknown_audio_codec():
    formats = [
        {'format_id': 'unknown', 'url': 'u', 'vcodec': 'avc1', 'height': 2160},
        {'format_id': 'video', 'url': 'u', 'vcodec': 'avc1', 'acodec': 'none', 'height': 720},
        {'format_id': 'english', 'url': 'u', 'vcodec': 'none', 'acodec': 'aac', 'language': 'en', 'abr': 320},
        {'format_id': 'portuguese', 'url': 'u', 'vcodec': 'none', 'acodec': 'aac', 'language': 'pt-BR', 'abr': 128},
    ]
    selector, _ = resolve_available_format(formats, 'Best', 'Auto', 'Original/best audio', audio_language='pt-BR')
    assert selector == 'best*[format_id="video"]+best*[format_id="portuguese"]'
    assert resolve_available_format(formats, 'Best', 'Auto', 'MP3', audio_language='pt-BR')[0] == 'best*[format_id="portuguese"]'
    with pytest.raises(ValueError, match='required audio language'):
        resolve_available_format(formats[:-1], 'Best', 'Auto', 'Original/best audio', audio_language='pt-BR')


def test_exact_stream_ids_reject_duplicate_or_incompatible_formats():
    video = {'format_id': 'v', 'url': 'u', 'vcodec': 'avc1', 'acodec': 'none', 'height': 720}
    audio = {'format_id': 'a', 'url': 'u', 'vcodec': 'none', 'acodec': 'aac', 'language': 'fr'}
    assert resolve_available_format([video, audio], '480p', 'Auto', 'Original/best audio',
                                    video_format_id='v', audio_format_id='a')[0] == 'best*[format_id="v"]+best*[format_id="a"]'
    with pytest.raises(ValueError, match='selected video stream'):
        resolve_available_format([video, {**video, 'vcodec': 'vp9'}, audio], 'Best', 'Auto', 'Original/best audio',
                                 video_format_id='v', audio_format_id='a')
    with pytest.raises(ValueError, match='selected audio stream'):
        resolve_available_format([video, audio, {**audio, 'language': 'en'}], 'Best', 'Auto', 'MP3', audio_format_id='a')
    with pytest.raises(ValueError, match='selected audio stream'):
        resolve_available_format([video, {**audio, 'vcodec': 'avc1'}], 'Best', 'Auto', 'Original/best audio',
                                 audio_format_id='a')
    with pytest.raises(ValueError, match='selected video stream'):
        resolve_available_format([{**video, 'has_drm': True}, audio], 'Best', 'Auto', 'Original/best audio',
                                 video_format_id='v')


@pytest.mark.parametrize(('formats', 'choice', 'label'), [
    (['audio', 'combined'], {'audio_format_id': 'audio'}, 'audio'),
    (['audio'], {'audio_format_id': 'audio'}, 'audio'),
    (['video'], {'video_format_id': 'video'}, 'video'),
    (['video', 'combined'], {'video_format_id': 'video'}, 'video'),
    (['protected'], {'video_format_id': 'protected'}, 'video'),
    ([], {'video_format_id': 'video'}, 'video'),
])
def test_unusable_exact_choice_is_reported_as_the_selected_stream(formats, choice, label):
    known = {
        'video': {'vcodec': 'avc1', 'acodec': 'none', 'height': 720},
        'audio': {'vcodec': 'none', 'acodec': 'aac'},
        'combined': {'vcodec': 'avc1', 'acodec': 'aac', 'height': 360},
        'protected': {'vcodec': 'avc1', 'acodec': 'aac', 'height': 360, 'has_drm': True},
    }
    with pytest.raises(ValueError) as error:
        resolve_available_format([{'format_id': name, 'url': 'u', **known[name]} for name in formats],
                                 'Best', 'Auto', 'Original/best audio', **choice)
    assert f'the selected {label} stream' in str(error.value).casefold()
    assert classify_failure(error.value)['code'] == 'Selected stream unavailable'
