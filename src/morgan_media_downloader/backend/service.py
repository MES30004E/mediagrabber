"""In-memory operation owner with optional native archive evidence publication."""
from __future__ import annotations

import copy
import hashlib
import json
import sqlite3
import stat
import threading
import time
from collections import OrderedDict
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlsplit
from uuid import UUID, uuid4

from ..archive_file import capture_completion_baseline, capture_output_set
from ..auth import (browser_profiles, cookies_unavailable, discover_browsers, requires_authentication,
                    verify_youtube_connection)
from ..database import ArchiveFileBaseline, Database
from ..downloader import AnalysisCapacityExceeded, analyse_with_authentication, download_job
from ..media_identity import verified_media_key
from ..models import DownloadJob, JobStatus
from ..paths import find_binary
from ..parsing import YOUTUBE_HOSTS, input_kind, is_watch_later, split_input
from ..youtube_companion.session import MODE as COMPANION_MODE
from ..yt_runtime import RuntimeSnapshot, YtDlpRuntimeManager, version_key
from .adapters import browser_payload, error_payload, inspection_payload, media_payload, options_from_payload, progress_payload, safe_text
from .protocol import Command, CommandType, Configuration, EventType, MAX_FRAME_BYTES, VERSION, WireMessage


_runtime_lock = threading.Lock()
_bundled_snapshot = None
MAX_SESSION_ITEMS = 5_000
MAX_SESSION_JOBS = 5_000
SIGN_IN_STATES = frozenset({
    'authenticated', 'reconnect', 'no_cookies', 'unconfirmed', 'verification_required', 'rate_limited',
    'provider_required', 'profile_missing', 'cookies_unavailable', 'source_missing', 'unavailable'})


def _is_companion_target(value: str) -> bool:
    try:
        url = urlsplit(value)
        if url.hostname is None and is_watch_later(value):
            url = urlsplit('https://' + value)
        return value == ':ytwatchlater' or (
            url.scheme == 'https' and url.hostname in (YOUTUBE_HOSTS | {'youtu.be'})
            and url.username is None and url.password is None and url.port in (None, 443))
    except ValueError:
        return False


def bundled_runtime() -> RuntimeSnapshot:
    global _bundled_snapshot
    with _runtime_lock:
        if _bundled_snapshot is None:
            from yt_dlp import YoutubeDL, version
            # Reuse the existing pinned plugin discovery/compatibility loader;
            # no manager initialization, disk cleanup, update or health request.
            YtDlpRuntimeManager._check_provider_imports()
            _bundled_snapshot = RuntimeSnapshot(version.__version__, 'Bundled', YoutubeDL)
        return _bundled_snapshot


def _yt_dlp_package_version() -> str | None:
    # Report package metadata without invoking runtime_factory, activating
    # the provider, looking up an update, or claiming download readiness.
    try:
        from yt_dlp.version import __version__ as value
    except ImportError:
        return None
    if isinstance(value, str) and len(value) <= 17 and value.isascii() and version_key(value) != (0,):
        return value
    return None


@dataclass
class Operation:
    command: Command
    stop: threading.Event = field(default_factory=threading.Event)
    thread: threading.Thread | None = None
    job: DownloadJob | None = None
    source_id: str | None = None
    attempt_id: str | None = None
    revision: int = 0
    started: bool = False
    finished: bool = False


class BackendService:
    def __init__(self, emit, runtime_factory=None, *, shared_archive: Path | None = None):
        self.emit = emit
        self.runtime_factory = runtime_factory or bundled_runtime
        self.shared_archive = shared_archive
        self.session_id = str(uuid4())
        self.lock = threading.RLock()
        self.sequence = 0
        self.ready = False
        self.closed = False
        self.operations: dict[str, Operation] = {}
        self.jobs: dict[str, Operation] = {}
        self.sources: dict[str, tuple[str, object, Configuration]] = {}
        self.completed_analyses: set[str] = set()
        self.responses = OrderedDict()
        self.seen: set[str] = set()
        self.fingerprints: dict[str, str] = {}

    def _send(self, kind, type, command=None, payload=None, operation=None, source_id=None, request_id=None):
        with self.lock:
            self.sequence += 1
            message = {'protocol_version': VERSION, 'kind': kind, 'type': str(type.value if isinstance(type, EventType) else type),
                       'request_id': command.request_id if command else request_id, 'session_id': self.session_id,
                       'job_id': operation.job.id if operation and operation.job else (command.job_id if command else None),
                       'source_id': source_id or (operation.source_id if operation else None),
                       'timestamp': datetime.now(timezone.utc).isoformat(), 'sequence': self.sequence,
                       'payload': payload or {}}
            if operation and operation.job:
                message.update(job_revision=operation.revision, attempt_id=operation.attempt_id)
            self.emit(WireMessage(**message).to_dict())

    def protocol_error(self, code, request_id=None):
        with self.lock:
            self._send('event', EventType.ERROR, payload={'error': error_payload(code)}, request_id=request_id)

    def _respond(self, command, status, result=None, code=None):
        payload = {'status': status}
        payload['error' if code else 'result'] = error_payload(code) if code else (result or {})
        self.responses[command.request_id] = payload
        self.seen.add(command.request_id)
        self.fingerprints[command.request_id] = self._fingerprint(command)
        while len(self.responses) > 4096:
            self.responses.popitem(last=False)
        self._send('response', command.type.value, command, payload)

    def handle(self, command: Command) -> bool:
        # Deduplicate before ALL effects, including shutdown. Reusing an ID with
        # different semantics is rejected rather than replaying a misleading ACK.
        with self.lock:
            if not self._validate_session(command):
                return True
            if command.request_id in self.seen:
                if self.fingerprints[command.request_id] != self._fingerprint(command):
                    payload = {'status': 'rejected', 'error': error_payload('request.reused')}
                else:
                    if command.type in (CommandType.INSPECT, CommandType.AUTH_CHECK):
                        pending = self.operations.get(command.request_id)
                        if pending is not None and not pending.finished:
                            return True  # The original request will receive one terminal response.
                    payload = self.responses.get(command.request_id) or {
                        'status': 'rejected', 'error': error_payload('request.expired')}
                self._send('response', command.type.value, command, payload)
                return True
        # Shutdown must join without the state lock held: workers need it to finish.
        if command.type == CommandType.SHUTDOWN:
            with self.lock:
                if not self._validate_session(command):
                    return True
            self.close()
            with self.lock:
                self._respond(command, 'completed')
            return False
        with self.lock:
            if not self._validate_session(command):
                return True
            if len(self.seen) >= 65536:
                self._send('response', command.type.value, command,
                           {'status': 'rejected', 'error': error_payload('session.limit')})
                return True
            if command.type == CommandType.HELLO:
                if VERSION not in command.payload.supported_versions:
                    self._respond(command, 'rejected', code='protocol.unsupported_version')
                    return True
                self.ready = True
                result = {'selected_version': VERSION, 'capabilities': [v.value for v in CommandType],
                          'max_frame_bytes': MAX_FRAME_BYTES, 'max_analysis_inputs': 100,
                          'max_concurrent_operations': 4, 'max_session_items': MAX_SESSION_ITEMS,
                          'durable_jobs': False, 'runtime_source': 'bundled', 'secret_ipc': False,
                          'media_tools_present': {name: bool(find_binary(name)) for name in ('ffmpeg', 'ffprobe')}}
                if package_version := _yt_dlp_package_version():
                    result['yt_dlp_package_version'] = package_version
                self._respond(command, 'completed', result)
                self._send('event', EventType.READY, command, result)
            elif command.type == CommandType.PING:
                self._respond(command, 'completed')
            elif command.type == CommandType.ANALYSE:
                if self._active_count() >= 4 or len(self.operations) >= 4096:
                    self._respond(command, 'rejected', code='worker.capacity')
                else:
                    op = Operation(command)
                    self.operations[command.request_id] = op
                    self._respond(command, 'accepted', {'operation_id': command.request_id})
                    self._start(op, self._analyse)
            elif command.type == CommandType.DOWNLOAD:
                self._enqueue(command)
            elif command.type == CommandType.INSPECT:
                self._start_inspection(command)
            elif command.type == CommandType.AUTH_SOURCES:
                self._respond(command, 'completed', {'browsers': [
                    browser_payload(source.name, browser_profiles(source.name)) for source in discover_browsers()]})
            elif command.type == CommandType.AUTH_CHECK:
                self._start_sign_in_check(command)
            elif command.type in (CommandType.CANCEL_ANALYSIS, CommandType.CANCEL_JOB):
                op = (self.operations.get(command.payload.target_request_id) if command.type == CommandType.CANCEL_ANALYSIS
                      else self.jobs.get(command.job_id))
                if not op or op.finished or (command.type == CommandType.CANCEL_ANALYSIS and op.job):
                    self._respond(command, 'rejected', code='operation.not_active')
                else:
                    if op.job and command.payload.expected_job_revision != op.revision:
                        self._respond(command, 'rejected', code='state.conflict')
                    else:
                        op.stop.set()
                        self._respond(command, 'accepted', {'cancellation': 'requested'})
            return True

    @staticmethod
    def _fingerprint(command):
        return hashlib.sha256(json.dumps(asdict(command), sort_keys=True, separators=(',', ':')).encode()).hexdigest()

    def _validate_session(self, command):
        if self.closed:
            self._send('response', command.type.value, command, {'status': 'rejected', 'error': error_payload('session.closed')})
            return False
        if command.type == CommandType.HELLO:
            valid = command.session_id is None or command.session_id == self.session_id
        else:
            valid = self.ready and command.session_id == self.session_id
        if not valid:
            self._send('response', command.type.value, command,
                       {'status': 'rejected', 'error': error_payload('session.mismatch' if self.ready else 'session.hello_required')})
        return valid

    def _active_count(self):
        return sum(not op.finished for op in (*self.operations.values(), *self.jobs.values()))

    def _start(self, op, target):
        op.thread = threading.Thread(target=target, args=(op,), name='morgan-backend-operation')
        op.thread.start()

    def _event(self, op, kind, payload=None, source_id=None):
        self._send('event', kind, op.command, payload, op, source_id)

    def _analyse(self, op):
        count = 0
        effective = ''
        allocated = []
        try:
            self._event(op, EventType.ANALYSIS_STARTED, {'operation_id': op.command.request_id})
            config = op.command.payload.config
            inputs = tuple(value for raw in op.command.payload.inputs for value in split_input(raw))
            if config.authentication_mode == 'None' and any(map(is_watch_later, inputs)):
                with self.lock:
                    if op.stop.is_set():
                        self._event(op, EventType.ANALYSIS_CANCELLED)
                    else:
                        self._event(op, EventType.AUTH_REQUIRED, {'mode': config.authentication_mode})
                        self._event(op, EventType.ANALYSIS_FAILED, {'error': error_payload(
                            'auth.required', 'auth', 'analysis', 'Watch Later requires an authorized signed-in session.')})
                    op.finished = True
                return
            if config.authentication_mode == COMPANION_MODE and not all(map(_is_companion_target, inputs)):
                with self.lock:
                    if op.stop.is_set():
                        self._event(op, EventType.ANALYSIS_CANCELLED)
                    else:
                        self._event(op, EventType.ANALYSIS_FAILED, {'error': error_payload(
                            'auth.companion_scope', 'input', 'analysis', 'Companion requires secure YouTube links.')})
                    op.finished = True
                return
            runtime = self.runtime_factory()
            for value in inputs:
                if op.stop.is_set(): break
                def status(message):
                    if 'Authentication required' in message:
                        self._event(op, EventType.AUTH_REQUIRED, {'mode': config.authentication_mode})
                with self.lock:
                    remaining_items = max(0, MAX_SESSION_ITEMS - len(self.sources))
                items, effective = analyse_with_authentication(
                    value, config.proxy_url, config.provider_url, config.provider_home,
                    config.authentication_mode, config.cookies_browser, config.browser_profile,
                    config.cookies_file, runtime, status, max_items=remaining_items)
                for item in items:
                    with self.lock:
                        if op.stop.is_set(): break
                        if len(self.sources) >= MAX_SESSION_ITEMS: raise AnalysisCapacityExceeded
                        source_id = str(uuid4())
                        self.sources[source_id] = (op.command.request_id, copy.deepcopy(item), config)
                        allocated.append(source_id)
                        count += 1
                        self._event(op, EventType.ANALYSIS_ITEM, {'item': media_payload(item, source_id)}, source_id)
            with self.lock:
                if op.stop.is_set():
                    for source_id in allocated:
                        self.sources.pop(source_id, None)
                    self._event(op, EventType.ANALYSIS_CANCELLED)
                else:
                    self.completed_analyses.add(op.command.request_id)
                    self._event(op, EventType.ANALYSIS_COMPLETED, {'count': count, 'effective_authentication': safe_text(effective)})
                op.finished = True
        except Exception as exc:
            with self.lock:
                for source_id in allocated:
                    self.sources.pop(source_id, None)
                if op.stop.is_set():
                    self._event(op, EventType.ANALYSIS_CANCELLED)
                elif isinstance(exc, AnalysisCapacityExceeded):
                    self._event(op, EventType.ANALYSIS_FAILED, {'error': error_payload(
                        'analysis.capacity', 'extraction', 'analysis', 'The analysis exceeds the session item limit.')})
                elif cookies_unavailable(exc):
                    self._event(op, EventType.ANALYSIS_FAILED, {'error': error_payload(
                        'auth.cookies_unavailable', 'input', 'analysis', 'The selected cookies could not be read.')})
                else:
                    auth_failed = requires_authentication(exc)
                    if auth_failed:
                        self._event(op, EventType.AUTH_FAILED, {'error': error_payload('auth.failed', 'auth', 'analysis', 'Authentication was not accepted.')})
                    self._event(op, EventType.ANALYSIS_FAILED,
                                {'error': error_payload('auth.failed', 'auth', 'analysis', 'Authentication was not accepted.')
                                 if auth_failed else error_payload('analysis.failed', 'extraction', 'analysis',
                                     'Analysis failed. Check authentication, connection and provider settings.')})
                op.finished = True

    def _start_inspection(self, command):
        payload = command.payload
        entry = self.sources.get(payload.source_id)
        if not entry or entry[0] != payload.analysis_request_id or entry[0] not in self.completed_analyses:
            self._respond(command, 'rejected', code='analysis.selection_invalid')
            return
        _, item, config = entry
        try:
            target = urlsplit(item.source_url)
            allowed = (target.scheme in ('http', 'https') and target.hostname and target.username is None
                       and target.password is None and not is_watch_later(item.source_url)
                       and input_kind(item.source_url) in ('url', 'youtube_music'))
        except ValueError:
            allowed = False
        if not allowed or (config.authentication_mode == COMPANION_MODE and not _is_companion_target(item.source_url)):
            self._respond(command, 'rejected', code='inspection.unsupported')
            return
        if self._single_slot_busy(command):
            return
        op = Operation(command, source_id=payload.source_id)
        self.operations[command.request_id] = op
        # Reserve the request before starting the thread. Never repeat work on
        # duplicate delivery, even before a terminal response exists.
        self.seen.add(command.request_id)
        self.fingerprints[command.request_id] = self._fingerprint(command)
        self._start(op, lambda current: self._inspect(current, item, config))

    def _single_slot_busy(self, command):
        """Reject a second request of a kind that runs one at a time."""
        busy = (self._active_count() >= 4 or len(self.operations) >= 4096 or any(
            not op.finished and op.command.type == command.type for op in self.operations.values()))
        if busy:
            self._respond(command, 'rejected', code='worker.capacity')
        return busy

    def _start_sign_in_check(self, command):
        if command.payload.config.authentication_mode in ('None', 'Auto'):
            # Auto could pick a source the user never chose for this check.
            self._respond(command, 'rejected', code='auth.check_unsupported')
            return
        if self._single_slot_busy(command):
            return
        op = Operation(command)
        self.operations[command.request_id] = op
        self.seen.add(command.request_id)
        self.fingerprints[command.request_id] = self._fingerprint(command)
        self._start(op, self._check_sign_in)

    def _check_sign_in(self, op):
        config = op.command.payload.config
        state = 'unavailable'
        try:
            if not op.stop.is_set():
                state = verify_youtube_connection(
                    config.authentication_mode, config.cookies_browser, config.browser_profile, config.cookies_file,
                    config.proxy_url, self.runtime_factory(), config.provider_url, config.provider_home).state
        except Exception:
            pass  # Report only a state: exception text can carry private paths.
        with self.lock:
            op.finished = True
            if op.stop.is_set():
                self._respond(op.command, 'rejected', code='auth.check_cancelled')
            else:
                self._respond(op.command, 'completed', {'state': state if state in SIGN_IN_STATES else 'unavailable'})

    def _inspect(self, op, item, config):
        result = None
        failure = 'inspection.failed'
        try:
            if not op.stop.is_set():
                items, _ = analyse_with_authentication(
                    item.source_url, config.proxy_url, config.provider_url, config.provider_home,
                    config.authentication_mode, config.cookies_browser, config.browser_profile,
                    config.cookies_file, self.runtime_factory(), single_video=True, max_items=1)
                expected = verified_media_key(item.media_identity)
                if len(items) == 1 and (expected is None or verified_media_key(items[0].media_identity) == expected):
                    result = inspection_payload(items[0], op.source_id)
                elif len(items) == 1:
                    failure = 'inspection.identity_changed'
        except Exception as exc:
            if requires_authentication(exc):
                failure = 'inspection.authentication_required'
        with self.lock:
            op.finished = True
            if op.stop.is_set():
                self._respond(op.command, 'rejected', code='inspection.cancelled')
            elif result is None:
                self._respond(op.command, 'rejected', code=failure)
            else:
                self._respond(op.command, 'completed', result)

    def _enqueue(self, command):
        payload = command.payload
        entries = [self.sources.get(s) for s in payload.source_ids]
        if (payload.analysis_request_id not in self.completed_analyses or any(
                not entry or entry[0] != payload.analysis_request_id for entry in entries)):
            self._respond(command, 'rejected', code='analysis.selection_invalid')
            return
        if self._active_count() + len(entries) > 4 or len(self.jobs) + len(entries) > MAX_SESSION_JOBS:
            self._respond(command, 'rejected', code='worker.capacity')
            return
        options = options_from_payload(payload.options)
        if not options.download_dir.strip():
            self._respond(command, 'rejected', code='download.destination_required')
            return
        if (options.destination_inode is not None or options.video_format_id or options.audio_format_id) and len(entries) != 1:
            self._respond(command, 'rejected', code='analysis.selection_invalid')
            return
        for _, item, analysis_config in entries:
            mode = (payload.config or analysis_config).authentication_mode
            if COMPANION_MODE in (mode, analysis_config.authentication_mode) and (
                    mode != analysis_config.authentication_mode or not _is_companion_target(item.source_url)):
                self._respond(command, 'rejected', code='auth.companion_scope')
                return
        ops = []
        for source_id, entry in zip(payload.source_ids, entries):
            _, item, analysis_config = entry
            config = payload.config or analysis_config
            selected_options = copy.deepcopy(options)
            selected_options.protect_distinct_output = True
            selected_options.authentication_mode = config.authentication_mode
            selected_options.cookies_browser = config.cookies_browser
            selected_options.browser_profile = config.browser_profile
            selected_options.cookies_file = config.cookies_file
            op = Operation(command, job=DownloadJob(copy.deepcopy(item), selected_options),
                           source_id=source_id, attempt_id=str(uuid4()), revision=1)
            self.jobs[op.job.id] = op
            ops.append((op, config))
        self._respond(command, 'accepted', {'jobs': [{'job_id': op.job.id, 'source_id': op.source_id,
                       'attempt_id': op.attempt_id, 'job_revision': op.revision} for op, _ in ops]})
        for op, config in ops:
            self._start(op, lambda current, c=config: self._download(current, c))

    def _download(self, op, config):
        try:
            runtime = self.runtime_factory()
            def progress(job):
                with self.lock:
                    if op.finished or op.stop.is_set(): return
                    op.revision += 1
                    if job.active_transfer_task and job.formats_playable and not op.started:
                        op.started = True
                        self._event(op, EventType.DOWNLOAD_STARTED, {'runtime_version': runtime.version,
                                                                    'formats_playable': job.formats_playable})
                    kind = EventType.DOWNLOAD_PROCESSING if job.active_postprocess_task or job.status == JobStatus.CONVERTING else EventType.DOWNLOAD_PROGRESS
                    self._event(op, kind, progress_payload(job))
            def diagnostic(category, message, level):
                # Third-party strings stay out of IPC; no paths, headers or exceptions.
                with self.lock:
                    if not op.finished:
                        self._event(op, EventType.DIAGNOSTIC, {'category': safe_text(category, 32), 'level': safe_text(level, 16),
                                                              'safe_message': 'Backend engine diagnostic.'})
            result = download_job(op.job, config.proxy_url, config.provider_url, config.provider_home,
                                  progress, op.stop, runtime, diagnostic)
            archive = self._native_archive_evidence(op, result)
            with self.lock:
                op.revision += 1
                if op.stop.is_set():
                    self._event(op, EventType.JOB_CANCELLED, {'retained_files': True})
                elif result.status not in (JobStatus.COMPLETED, JobStatus.COMPLETED_WARNINGS):
                    auth_failed = requires_authentication(result.error)
                    if auth_failed:
                        failure = error_payload('auth.failed', 'auth', 'download', 'Authentication was not accepted.')
                        self._event(op, EventType.AUTH_FAILED, {'error': failure})
                    elif result.failure_code == 'Cookies unavailable':
                        # Every other item would fail the same way, so a batch must stop for sign-in.
                        failure = error_payload('auth.cookies_unavailable', 'auth', 'download',
                                                'The selected cookies could not be read.')
                    elif op.job.options.audio_language and result.failure_code == 'Required audio language unavailable':
                        failure = error_payload('download.audio_language_unavailable', 'transfer', 'format',
                                                'The required audio language is unavailable.')
                    elif ((op.job.options.video_format_id or op.job.options.audio_format_id) and
                          result.failure_code == 'Selected stream unavailable'):
                        failure = error_payload('download.stream_unavailable', 'transfer', 'format',
                                                'The selected media stream is no longer available or compatible.')
                    else:
                        failure = error_payload('download.failed', 'transfer', 'download',
                                                'Download failed. Check the source and settings.')
                    self._event(op, EventType.DOWNLOAD_FAILED, {'error': failure})
                else:
                    if archive is not None:
                        self._publish_native_archive(op, result, *archive)
                    self._event(op, EventType.DOWNLOAD_COMPLETED, {'status': result.status.value,
                        'final_files': [safe_text(v, 8192) for v in result.final_files[:100]],
                        'warnings': [safe_text(v) for v in result.warnings[:100]],
                        'verification_performed': bool(result.verification)})
                # Keep the operation for job-budget accounting and thread
                # joining, but release the mutable download data after the
                # final correlated event. Replay uses the cached response.
                op.finished = True
                op.job = None
        except Exception:
            with self.lock:
                try:
                    self._event(op, EventType.JOB_CANCELLED if op.stop.is_set() else EventType.DOWNLOAD_FAILED,
                                {'error': error_payload('download.failed', 'transfer', 'download')})
                finally:
                    op.finished = True
                    op.job = None

    def _native_archive_evidence(self, op, result):
        if (self.shared_archive is None or op.stop.is_set() or not Database.archive_candidate_eligible(result)
                or result.resolved_media_identity != result.item.media_identity):
            return None
        try:
            root = Path(op.job.options.download_dir)
            def owned_destination() -> bool:
                entry = root.lstat()
                return (stat.S_ISDIR(entry.st_mode) and (entry.st_dev, entry.st_ino) ==
                        (op.job.options.destination_device, op.job.options.destination_inode))
            output = Path(result.output_file)
            if output.parent != root or not owned_destination():
                return None
            before = output.lstat()
            if not stat.S_ISREG(before.st_mode):
                return None
            single = Database.archive_primary_is_only_output(result)
            captured = capture_completion_baseline(output, op.stop.is_set) if single else None
            files = () if single else capture_output_set(result.final_files, result.output_file, op.stop.is_set)
            after = output.lstat()
            if (not owned_destination() or not stat.S_ISREG(after.st_mode)
                    or (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) !=
                        (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns)):
                return None
        except OSError:
            return None
        return (ArchiveFileBaseline(*captured) if captured else None,
                tuple((path, ArchiveFileBaseline(*item)) for path, item in files))

    def _publish_native_archive(self, op, result, baseline, files):
        # Optional archive bookkeeping must not turn a finished transfer into
        # a failed download. Emit a safe diagnostic, not a private path or SQL.
        try:
            path = self.shared_archive
            if path is None:
                return
            if path.is_symlink() or (path.exists() and not path.is_file()):
                raise OSError("Invalid archive target")
            database = Database(path, timeout=0.2)
            try:
                database.record_native_archive_completion(result, UUID(op.attempt_id), baseline=baseline, files=files)
            finally:
                database.close()
        except (OSError, ValueError, sqlite3.Error):
            self._event(op, EventType.DIAGNOSTIC, {'category': 'archive', 'level': 'warning',
                                                  'safe_message': 'Download archive could not be updated.'})

    def wait_idle(self, timeout):
        deadline = time.monotonic() + timeout
        with self.lock:
            threads = [op.thread for op in (*self.operations.values(), *self.jobs.values()) if op.thread]
        for thread in threads:
            thread.join(max(0, deadline - time.monotonic()))
        return all(not t.is_alive() for t in threads)

    def close(self):
        with self.lock:
            self.closed = True
            ops = list(self.operations.values()) + list(self.jobs.values())
            for op in ops:
                if not op.finished: op.stop.set()
        for op in ops:
            if op.thread: op.thread.join()
