"""Explicit Swift-facing DTOs, independent of internal dataclass layouts."""
from __future__ import annotations

import re
import math
from collections import Counter
from pathlib import PurePosixPath
from urllib.parse import urlsplit, urlunsplit

from ..logging_setup import redact_secrets
from ..media_details import format_identifier, language_code
from ..models import DownloadOptions
from .protocol import ProtocolError, object_fields, string


def safe_text(value: str, limit=1024) -> str:
    cleaned = redact_secrets(str(value))
    cleaned = re.sub(r'(?i)\b(token|password|cookie|authorization|secret|signature|sig|api_key)\s*[:=].*',
                     r'\1=[redacted]', cleaned)
    return cleaned[:limit]


def display_url(value: str) -> str:
    try:
        parts = urlsplit(value)
        if parts.scheme not in ('https', 'http') or not parts.hostname:
            return ''
        return safe_text(urlunsplit((parts.scheme, parts.hostname, parts.path, '', '')))
    except ValueError:
        return ''


def media_payload(item, source_id: str) -> dict:
    from ..media_identity import verified_media_key
    payload = {'source_id': source_id, 'title': safe_text(item.title), 'uploader': safe_text(item.uploader),
            'display_url': display_url(item.source_url), 'original_display_url': display_url(item.original_url),
            'duration_seconds': finite(item.duration), 'source': safe_text(item.source),
            'playlist_index': finite(item.playlist_index), 'confidence': finite(item.confidence),
            'collection_title': safe_text(item.collection_title), 'collection_type': safe_text(item.collection_type),
            'available_subtitles': [safe_text(v, 64) for v in item.available_subtitles[:100]],
            'automatic_captions': [safe_text(v, 64) for v in item.automatic_captions[:100]]}
    if identity := verified_media_key(item.media_identity):
        payload['media_identity'] = identity
    return payload


def inspection_payload(item, source_id: str) -> dict:
    details = item.inspection
    found = details.get('formats') or []
    counts = Counter(row.get('id') for row in found)
    formats = []
    for row in found[:256]:
        if not (identifier := format_identifier(row.get('id'))):
            continue
        height = row.get('height')
        formats.append({'id': identifier, 'height': height if type(height) is int and 0 < height <= 65535 else None,
                        'video': row.get('video') is True, 'audio': row.get('audio') is True,
                        'extension': format_identifier(row.get('extension')),
                        'language': language_code(row.get('language')),
                        'selectable': counts[identifier] == 1 and row.get('selectable') is not False,
                        'video_only': row.get('video') is True and row.get('audio_codec') == 'none',
                        'audio_only': row.get('audio') is True and row.get('video_codec') == 'none',
                        'original': row.get('original') is True, 'default': row.get('default') is True})
    def languages(values):
        return list(dict.fromkeys(code for value in values[:100] if (code := language_code(value))))
    return {'source_id': source_id, 'duration_seconds': finite(item.duration), 'required_audio_language': True,
            'exact_stream_selection': True,
            'available_subtitles': languages(item.available_subtitles),
            'automatic_captions': languages(item.automatic_captions), 'formats': formats,
            'formats_truncated': details.get('formats_truncated') is True or len(found) > 256}


OPTION_STRINGS = ('compatibility', 'quality', 'container', 'audio_format', 'audio_bitrate',
                  'subtitle_source', 'subtitle_language', 'audio_language', 'video_format_id', 'audio_format_id',
                  'filename_template', 'download_dir')
OPTION_BOOLS = ('embed_thumbnail', 'embed_metadata', 'embed_chapters', 'embed_subtitles',
                'write_subtitles', 'verify_postprocessing', 'keep_original')


def options_from_payload(value: dict) -> DownloadOptions:
    identity_fields = ('destination_device', 'destination_inode')
    object_fields(value, OPTION_STRINGS + OPTION_BOOLS + identity_fields)
    if any(key in value for key in identity_fields) and not all(
            type(value.get(key)) is int and 0 <= value[key] < 2**64 for key in identity_fields):
        raise ProtocolError('protocol.invalid_message')
    for key, val in value.items():
        if key in OPTION_STRINGS:
            string(val)
        elif key in OPTION_BOOLS and type(val) is not bool:
            raise ProtocolError('protocol.invalid_message')
    audio_language = value.get('audio_language', '')
    if audio_language and language_code(audio_language) != audio_language:
        raise ProtocolError('protocol.invalid_message')
    video_id, audio_id = value.get('video_format_id', ''), value.get('audio_format_id', '')
    if (any(v and format_identifier(v) != v for v in (video_id, audio_id)) or
            (audio_id and (audio_language or audio_id == video_id)) or
            (video_id and value.get('audio_format', 'Original/best audio') != 'Original/best audio')):
        raise ProtocolError('protocol.invalid_message')
    template = PurePosixPath(value.get('filename_template', '%(title)s.%(ext)s').replace('\\', '/'))
    if template.is_absolute() or '..' in template.parts:
        raise ProtocolError('protocol.invalid_message')
    # Explicit fields; additions to internal DownloadOptions do not change this schema.
    return DownloadOptions(**value)


def progress_payload(job) -> dict:
    return {'stage': safe_text(job.postprocessing_stage), 'downloaded_bytes': finite(job.downloaded_bytes, 0),
            'total_bytes': finite(job.total_bytes) or None, 'total_is_estimate': True,
            'percent': min(100., max(0., finite(job.progress, 0))) if job.total_bytes else None,
            'speed_bytes_per_second': finite(job.speed, 0), 'eta_seconds': finite(job.eta),
            'fragment_index': finite(job.fragment_index), 'fragment_count': finite(job.fragment_count)}


def finite(value, default=None):
    return value if type(value) in (int, float) and math.isfinite(value) else default


MAX_BROWSER_PROFILES = 64


def browser_payload(name: str, profiles) -> dict:
    """Profile names and identifiers for a local picker; never cookie data."""
    listed = []
    for label, directory in profiles:
        if not directory or len(directory) > 4096 or not directory.isprintable():
            continue  # An empty directory is yt-dlp's own default, not a profile.
        label = ' '.join(''.join(c if c.isprintable() else ' ' for c in label).split())
        listed.append({'id': directory, 'name': label[:128] or directory[:128]})
        if len(listed) == MAX_BROWSER_PROFILES:
            break
    return {'name': name, 'profiles': listed}


def error_payload(code: str, category='protocol', stage='validation', message='Command could not be processed.') -> dict:
    return {'code': code, 'category': category, 'stage': stage, 'safe_message': message,
            'retryable': False, 'retry_options': [], 'diagnostic_id': None}
