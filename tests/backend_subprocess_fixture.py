"""Test-only yt-dlp boundary; the real worker/parser/auth chain is unchanged."""
import sys
import os
import subprocess
import time
from morgan_media_downloader import downloader
from morgan_media_downloader.backend.worker import main


class FixtureYDL:
    def __init__(self, params): self.params = params
    def __enter__(self): return self
    def __exit__(self, *_): pass
    def extract_info(self, target, download=False):
        assert download is False
        if target == 'https://example.test/reported-details':
            info = {'title': 'Reported details fixture', 'webpage_url': target, 'duration': 125,
                    'subtitles': {'fr': []}, 'automatic_captions': {'de': []}}
            if self.params.get('noplaylist'):
                info['formats'] = [
                    {'format_id': 'v1', 'url': 'https://fixture.test/stream?secret=fixture',
                     'height': 720, 'ext': 'mp4', 'vcodec': 'avc1', 'acodec': 'none'},
                    {'format_id': 'a1', 'url': 'https://fixture.test/audio', 'ext': 'm4a',
                     'vcodec': 'none', 'acodec': 'aac', 'language': 'fr'},
                    {'format_id': 'combined', 'url': 'https://fixture.test/combined', 'height': 360, 'ext': 'mp4',
                     'vcodec': 'avc1', 'acodec': 'aac', 'language': 'de'}]
            return info
        if target in {'https://example.test/playlist-5000', 'https://example.test/playlist-5001'}:
            size = int(target.rsplit('-', 1)[1])
            return {'title': 'Large synthetic playlist', 'entries': [
                {'title': f'Playlist clip {i}', 'webpage_url': f'https://example.test/clip/{i}'}
                for i in range(size)
            ]}
        assert target == ':ytwatchlater'
        if os.environ.get('MEDIAGRABBER_FIXTURE_ANALYSIS_PACING') == 'progress':
            time.sleep(0.85)
        elif os.environ.get('MEDIAGRABBER_FIXTURE_ANALYSIS_PACING') == 'stall':
            time.sleep(8)
        print('human output cookie=private-value')
        print('stderr cookie=private-value', file=sys.stderr)
        os.write(1, b'native stdout cookie=private-value\n')
        os.write(2, b'native stderr cookie=private-value\n')
        subprocess.run([sys.executable, '-c', "import sys; print('child stdout cookie=private-value'); print('child stderr cookie=private-value', file=sys.stderr)"], check=True)
        return {'title': 'Fixture token=private-value', 'webpage_url': 'https://youtube.test/watch?v=fixture',
                'thumbnail': 'https://image.test/?sig=private-value', 'http_headers': {'Cookie': 'private-value'}}


if os.environ.get('MEDIAGRABBER_FIXTURE_SIGN_IN'):
    # Made-up browsers and a made-up verdict: no profile, Keychain or network.
    from morgan_media_downloader import auth
    from morgan_media_downloader.backend import service

    def check(mode, browser, profile, cookies_file, proxy, *_):
        assert (mode, browser, cookies_file, proxy) == ('Browser Cookies', 'Chrome', '', 'socks5h://127.0.0.1:1080')
        return auth.YouTubeConnection('authenticated' if profile == 'Profile 2' else 'reconnect', 'cookie=private-value')

    service.discover_browsers = lambda: [auth.BrowserSource('Chrome', None), auth.BrowserSource('Safari', None)]
    service.browser_profiles = lambda name: (
        [('Personal', 'Default'), ('Work', 'Profile 2')] if name == 'Chrome' else [('Default', '')])
    service.verify_youtube_connection = check

downloader._ydl_class = lambda *_: FixtureYDL
raise SystemExit(main())
