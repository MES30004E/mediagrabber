from __future__ import annotations

import copy
import os
import re
import sqlite3
import subprocess
import sys
import threading
import time
from collections import Counter
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable
from uuid import UUID, uuid4

from PySide6.QtCore import QTimer, Qt, QUrl, Slot, QEvent, QSignalBlocker
from PySide6.QtGui import QAction, QDesktopServices, QFontDatabase, QPixmap
from PySide6.QtWidgets import (
    QAbstractItemView, QApplication, QCheckBox, QComboBox, QDialog, QDialogButtonBox,
    QFileDialog, QFormLayout, QGridLayout, QGroupBox, QHBoxLayout, QHeaderView, QLabel,
    QLineEdit, QMainWindow, QMenu, QMessageBox, QPlainTextEdit, QProgressBar, QPushButton,
    QSpinBox, QSplitter, QTableView, QTableWidget, QTableWidgetItem,
    QTextEdit, QToolButton, QVBoxLayout, QWidget, QScrollArea, QLayout,
)

from . import DISPLAY_NAME, __version__
from .archive_batch import check_archive_batch
from .archive_file import capture_completion_baseline, capture_output_set
from .archive_lease import ArchiveIdentityLease, claim_archive_identity
from .archive_policy import Admission, BatchEntry
from .database import ArchiveFileBaseline, Database
from .collection_controls import CollectionControls
from .queue_collections import assign_collections, collection_key
from .queue_batch import BatchOutcome, QueueBatch
from .queue_restart import QueueRestart
from .file_removal import FileRemovalResult, FileRemovalService
from .display_format import human_bytes, human_duration
from .history_presentation import HistoryRefreshState, history_row
from .queue_model import JOB_ID_ROLE, QueueProgressDelegate, QueueTableModel
from .queue_selection import QueueFilterProxyModel, STATUS_GROUPS, restore_ids, select_rows, status_matches, visible_rows
from .console import ConsoleEvent, ConsoleStore, console_event_matches
from .diagnostics import run_checks
from .downloader import analyse_with_authentication, download_job
from .file_ownership import (delete_owned_files,
                             prepare_resumable_job, primary_output)
from .keychain import load_proxy_password, save_proxy_password
from .job_diagnostics import diagnostics_text, status_summary
from .local_converter import (
    AUDIO_BITRATES, AUDIO_CODECS, CONTAINERS, FRAME_RATES, PROFILES, QUALITY_LEVELS,
    RESOLUTIONS, SUBTITLE_MODES, VIDEO_CODECS, ConversionOptions, analyse_local_video,
    build_conversion_plan, convert_local_video, default_conversion_output,
    detect_ffmpeg_encoders, format_analysis, output_with_container, preset_options,
)
from .managed_tor import ManagedTor
from .models import DownloadJob, DownloadOptions, JobStatus, MediaItem
from .media_details import language_code
from .media_identity import verified_media_key
from .network import ProxyConfig, classify_tor_target, detect_tor, managed_tor_health, test_tor_connection, tor_exit_ip
from .network import test_media_connection
from .organisation import organised_folder
from .parsing import input_kind, split_input
from .paths import application_support_dir, logs_dir
from .provider import check_provider
from .settings import AppSettings, SettingsStore
from .scheduler_policy import DispatchCapacity, interrupt_unowned_job, reconcile_stuck_job
from .settings_window import SettingsWindow
from .tasks import TaskManager
from .thumbnail_cache import fetch_thumbnail
from .subtitle_mux import friendly_language
from .torrent import (TORRENT_TOR_ERROR, TorrentMetadata, analyse_torrent, download_torrent,
                      fetch_magnet_metadata, validate_torrent_connection)
from .yt_runtime import RuntimeSnapshot, YtDlpRuntimeManager, get_runtime_manager
from .ui_components import NavigationShell, page_heading, polish_table, DisclosureSection, MediaSelectionTable, StatusLabel
from .theme import apply_theme
from .queue_presentation import QueuePresentation
from .auth import connection_failure, requires_authentication


class DropInput(QPlainTextEdit):
    def __init__(self):
        super().__init__()
        self.setAcceptDrops(True)
        self.setPlaceholderText("Paste URLs or search terms here — one per line")
        self.setMaximumHeight(92)

    def dragEnterEvent(self, event):
        if event.mimeData().hasUrls() or event.mimeData().hasText():
            event.acceptProposedAction()
            self._drop_feedback(True)

    def _drop_feedback(self, active):
        self.setProperty("dropActive", active)
        self.style().unpolish(self); self.style().polish(self)

    def dragLeaveEvent(self, event):
        self._drop_feedback(False); event.accept()

    def dropEvent(self, event):
        self._drop_feedback(False)
        urls = [url.toLocalFile() if url.isLocalFile() else url.toString() for url in event.mimeData().urls()]
        self.insertPlainText("\n".join(urls) if urls else event.mimeData().text())
        event.acceptProposedAction()


@dataclass
class AnalysisContext:
    analysis_id: str
    original_input: str
    purpose: str
    options: DownloadOptions
    timestamp: str = field(default_factory=lambda: datetime.now(timezone.utc).isoformat())
    input_types: tuple[str, ...] = ()


def _analysis_operation(values: list[str], proxy: str | None, settings: AppSettings,
                        runtime: RuntimeSnapshot, context: AnalysisContext,
                        cancel_event: threading.Event, progress: Callable[[object], None]) -> dict[str, Any]:
    result: list[MediaItem] = []
    torrent = None
    effective_auth: list[str] = []
    for value in values:
        if cancel_event.is_set():
            break
        kind = input_kind(value)
        progress("Fetching torrent metadata…" if kind == "torrent" else
                 "Matching Spotify track…" if kind == "spotify" else
                 "Searching…" if kind == "search" else "Fetching metadata…")
        if kind == "torrent":
            torrent = (fetch_magnet_metadata(value, settings.aria2c_path)
                       if value.lower().startswith("magnet:?") else analyse_torrent(value))
            result.extend(torrent.media_items())
        else:
            items, used_auth = analyse_with_authentication(
                value, proxy, settings.provider_base_url, settings.provider_server_home,
                settings.authentication_mode, settings.cookies_browser, settings.browser_profile,
                settings.cookies_file, runtime, lambda message: progress(message))
            result.extend(items); effective_auth.append(used_auth)
    return {"items": result, "torrent": torrent, "context": context, "authentication": effective_auth}


@dataclass(frozen=True)
class _DownloadResult:
    job: DownloadJob
    baseline: ArchiveFileBaseline | None = None
    files: tuple[tuple[str, ArchiveFileBaseline], ...] = ()


def _media_download_operation(job: DownloadJob, proxy: str | None, settings: AppSettings,
                              runtime: RuntimeSnapshot, cancel_event: threading.Event,
                              progress: Callable[[object], None], managed_tor: ManagedTor | None = None) -> DownloadJob | _DownloadResult:
    owned = copy.deepcopy(job)
    circuit = None
    if managed_tor is not None:
        circuit = lambda current, attempt: _rotate_managed_tor(managed_tor, runtime)
    result = download_job(owned, proxy, settings.provider_base_url, settings.provider_server_home,
                        lambda value: progress(copy.deepcopy(value)), cancel_event, runtime,
                        lambda category, message, level: progress({"console": (category, message, level),
                                                                   "job_id": owned.id}), circuit)
    if result.resolved_media_identity == result.item.media_identity and Database.archive_candidate_eligible(result):
        if Database.archive_primary_is_only_output(result):
            evidence = capture_completion_baseline(Path(result.output_file), cancel_event.is_set)
            if evidence is not None:
                return _DownloadResult(result, ArchiveFileBaseline(*evidence))
        else:
            files = capture_output_set(result.final_files, result.output_file, cancel_event.is_set)
            if files:
                return _DownloadResult(result, files=tuple((path, ArchiveFileBaseline(*item)) for path, item in files))
    return result


def _reviewed_media_download_operation(database: Database, job: DownloadJob, key: str, proxy, settings,
                                       runtime, cancel_event, progress, tor):
    plan = check_archive_batch(database, [BatchEntry(key, force=job.force_archive_redownload)],
                               cancelled=cancel_event.is_set)
    if plan is None or plan[0] not in {Admission.NEW, Admission.MISSING, Admission.FORCED}:
        job.status = JobStatus.PAUSED
        job.active_extractor_task = job.active_transfer_task = job.active_postprocess_task = False
        job.postprocessing_stage = ""
        job.technical_details = {
            Admission.EXISTING: "A verified copy now exists. Review the download archive before retrying.",
            Admission.STORAGE_UNAVAILABLE: "Storage unavailable. Reconnect it before resuming.",
            Admission.NEEDS_VERIFICATION: "Download archive evidence needs verification before resuming.",
        }.get(plan[0] if plan else None, "Archive check cancelled.")
        return job
    if (plan[0] in {Admission.MISSING, Admission.FORCED} and not job.fresh_archive_destination
            and not (job.created_job_directory and job.options.destination_inode is not None)):
        target = Path(job.options.download_dir) / f"MediaGrabber-{uuid4()}"
        job.options.download_dir = job.created_job_directory = str(target)
        job.fresh_archive_destination = job.options.protect_distinct_output = True
    return _media_download_operation(job, proxy, settings, runtime, cancel_event, progress, tor)


def _rotate_managed_tor(tor: ManagedTor, runtime: RuntimeSnapshot) -> dict[str, object]:
    health, detail = managed_tor_health(tor, runtime)
    if health != "internet_working": raise RuntimeError(f"Managed Tor health check failed: {detail}")
    previous = tor_exit_ip(tor.proxy_url or "", runtime)
    result = tor.request_new_circuit()
    health, detail = managed_tor_health(tor, runtime)
    if health != "internet_working": raise RuntimeError(f"Managed Tor health check failed after NEWNYM: {detail}")
    current = tor_exit_ip(tor.proxy_url or "", runtime)
    changed = bool(previous and current and previous != current)
    tor.previous_exit_ip = previous; tor.current_exit_ip = current; tor.circuit_changed = changed
    return {**result, "previous_exit_ip": previous, "current_exit_ip": current, "changed": changed}


def _managed_tor_diagnostics(tor: ManagedTor, runtime: RuntimeSnapshot) -> tuple[str, str, str]:
    state, detail = managed_tor_health(tor, runtime)
    address = tor_exit_ip(tor.proxy_url or "", runtime) if state == "internet_working" else ""
    if address: tor.current_exit_ip = address
    return state, detail, address


def _torrent_download_operation(job: DownloadJob, settings: AppSettings,
                                cancel_event: threading.Event,
                                progress: Callable[[object], None]) -> DownloadJob:
    owned = copy.deepcopy(job)
    return download_torrent(owned, settings, lambda value: progress(copy.deepcopy(value)), cancel_event)


def _wait_for_tor_operation(tor: ManagedTor, payload: object, cancel_event: threading.Event,
                            progress: Callable[[object], None]) -> object:
    progress("Waiting for Managed Tor to reach bootstrap 100%…")
    while not cancel_event.wait(0.2):
        if tor.state == "Connected":
            return payload
        if tor.state == "Failed":
            raise ConnectionError(tor.last_error or "Managed Tor failed to start")
    return payload


class SetupDialog(QDialog):
    def __init__(self, settings: AppSettings, parent=None, runtime_manager: YtDlpRuntimeManager | None = None,
                 results=None):
        super().__init__(parent)
        self.setWindowTitle("First-run check")
        self.resize(860, 460)
        layout = QVBoxLayout(self)
        layout.addWidget(QLabel(f"{DISPLAY_NAME} checked the local components it can use. Optional components may be configured later."))
        table = QTableWidget(0, 3); table.setHorizontalHeaderLabels(["Component", "Status", "Details"])
        table.setEditTriggers(QAbstractItemView.EditTrigger.NoEditTriggers)
        table.setTextElideMode(Qt.TextElideMode.ElideNone)
        table.horizontalHeader().setSectionResizeMode(0, QHeaderView.ResizeMode.ResizeToContents)
        table.horizontalHeader().setSectionResizeMode(1, QHeaderView.ResizeMode.ResizeToContents)
        table.horizontalHeader().setSectionResizeMode(2, QHeaderView.ResizeMode.Stretch)
        for result in (results if results is not None else run_checks(settings, runtime_manager)):
            row = table.rowCount(); table.insertRow(row)
            table.setItem(row, 0, QTableWidgetItem(result.name))
            status = QTableWidgetItem(result.status or ("Available" if result.available else "Not available"))
            status.setText("● " + status.text()); status.setForeground(Qt.GlobalColor.darkGreen if result.available else Qt.GlobalColor.darkYellow)
            table.setItem(row, 1, status)
            table.setItem(row, 2, QTableWidgetItem(result.detail))
        layout.addWidget(table)
        buttons = QDialogButtonBox(QDialogButtonBox.StandardButton.Ok)
        buttons.accepted.connect(self.accept); layout.addWidget(buttons)


class MainWindow(QMainWindow):
    def __init__(self, runtime_manager: YtDlpRuntimeManager | None = None):
        super().__init__()
        self.runtime_manager = runtime_manager or get_runtime_manager()
        if not self.runtime_manager.initialized: self.runtime_manager.initialize()
        self.settings_store = SettingsStore(); self.settings = self.settings_store.load()
        self.database = Database(); self.items: list[MediaItem] = []
        self._item_overrides: dict[int, dict] = {}
        self._inspection_generation = 0
        self._inspection_busy = False
        self.media_details_dialog = None
        self.torrent_context: TorrentMetadata | None = None
        self.jobs = {job.id: job for job in self.database.load_jobs()}
        self._history_refresh_state = HistoryRefreshState()
        self.task_manager = TaskManager(self)
        self.queue_batch = QueueBatch(self)
        self.queue_batch.changed.connect(self._queue_batch_progress)
        self.queue_batch.finished.connect(self._queue_batch_finished)
        self.file_removal = FileRemovalService(self.task_manager, self)
        self.file_removal.completed.connect(self._file_cleanup_finished)
        self._delete_slice_ids = ()
        self.console_store = ConsoleStore(parent=self)
        self.console_job_filter = ""
        self.selected_job_id = ""
        self._queue_selection_ids: set[str] = set()
        self.details_dialog: QDialog | None = None
        self.details_dialog_text: QPlainTextEdit | None = None
        self.active: dict[str, str] = {}
        self._dispatch_attempts: dict[str, UUID] = {}
        self._archive_leases: dict[str, ArchiveIdentityLease] = {}
        self._archive_review_busy = False
        self.analysis_task_id = ""
        self.analysis_contexts: dict[str, AnalysisContext] = {}
        self.displayed_input = ""
        self.analysis_stale = False
        self._closing = False
        self.pending_removals: dict[str, bool] = {}
        self._removal_eligibility: dict[str, Callable[[DownloadJob], bool]] = {}
        self.queue_restart = QueueRestart(self.task_manager, self.queue_batch, self.database,
            lambda: self.jobs, lambda: self.active, lambda: self.pending_removals, self)
        self.queue_restart.persisted.connect(self._history_refresh_state.invalidate)
        self.pending_restarts = self.queue_restart.pending
        self.proxy_passwords: dict[str, str] = {}
        self.external_tor_port: int | None = None
        self.tor_internet_state = "unknown"
        self.managed_tor = ManagedTor(self.settings.tor_browser_path)
        self.clean_marker = application_support_dir() / "running.marker"
        self.previous_crash = self.clean_marker.exists()
        self.clean_marker.write_text(str(os.getpid()), encoding="utf-8")
        self.setWindowTitle(DISPLAY_NAME)
        self.setWindowFlag(Qt.WindowType.WindowFullscreenButtonHint, True)
        self.setMinimumSize(900, 650)
        if self.settings.remember_window_size: self.resize(self.settings.window_width, self.settings.window_height)
        else: self.resize(1180, 760)
        if self.settings.remember_window_position and self.settings.window_x is not None and self.settings.window_y is not None:
            self.move(self.settings.window_x, self.settings.window_y)
        self.setAcceptDrops(True)
        self._build_ui(); self._build_menu(); self._apply_theme(); self._refresh_queue(); self._refresh_history()
        QApplication.instance().styleHints().colorSchemeChanged.connect(self._system_appearance_changed)
        self.console_store.append("APP", f"{DISPLAY_NAME} started")
        self.dispatch_timer = QTimer(self); self.dispatch_timer.timeout.connect(self._dispatch); self.dispatch_timer.start(500)
        self.watchdog_timer = QTimer(self); self.watchdog_timer.timeout.connect(self._watchdog_jobs); self.watchdog_timer.start(2000)
        self.connection_timer = QTimer(self); self.connection_timer.timeout.connect(self._refresh_connection_status); self.connection_timer.start(500)
        self.clipboard_timer = QTimer(self); self.clipboard_timer.timeout.connect(self._check_clipboard); self.clipboard_timer.start(1500)
        self.startup_timer = QTimer(self); self.startup_timer.setSingleShot(True); self.startup_timer.timeout.connect(self._start_yt_dlp_update_check)
        if self.settings.yt_dlp_check_updates_on_startup:
            self.startup_timer.start(250)
        self.diagnostics_timer = QTimer(self); self.diagnostics_timer.setSingleShot(True); self.diagnostics_timer.timeout.connect(self._initial_checks); self.diagnostics_timer.start(150)
        if self.settings.connection_mode == "Managed Tor" and self.settings.managed_tor_auto_start:
            self.tor_start_timer = QTimer(self); self.tor_start_timer.setSingleShot(True); self.tor_start_timer.timeout.connect(self.managed_tor.start); self.tor_start_timer.start(300)
        if self.settings_store.last_warning:
            self.settings_warning_timer = QTimer(self); self.settings_warning_timer.setSingleShot(True); self.settings_warning_timer.timeout.connect(self._show_settings_warning); self.settings_warning_timer.start(400)

    def _build_ui(self):
        self.tabs = NavigationShell(); self.setCentralWidget(self.tabs)
        self.tabs.collapsedChanged.connect(lambda collapsed: setattr(self.settings, "sidebar_collapsed", collapsed))
        self.tabs.setCollapsed(self.settings.sidebar_collapsed)
        download_tab = QWidget(); outer = QVBoxLayout(download_tab)
        outer.setContentsMargins(22, 14, 22, 12); outer.setSpacing(6)
        self.banner = QWidget(); banner_row = QHBoxLayout(self.banner); banner_row.setContentsMargins(8, 4, 8, 4)
        self.banner_text = QLabel(); self.banner_analyse = QPushButton("Analyse"); self.banner_download = QPushButton("Download"); self.banner_dismiss = QPushButton("Dismiss")
        banner_row.addWidget(self.banner_text, 1); banner_row.addWidget(self.banner_analyse); banner_row.addWidget(self.banner_download); banner_row.addWidget(self.banner_dismiss)
        self.banner_analyse.clicked.connect(self._use_banner_analyse); self.banner_download.clicked.connect(self._use_banner_download); self.banner_dismiss.clicked.connect(self.banner.hide)
        self.banner.setStyleSheet("background: palette(alternate-base); border-radius: 6px;")
        self.banner.hide(); outer.addWidget(self.banner)
        if self.previous_crash:
            self.banner_text.setText(f"{DISPLAY_NAME} did not close normally last time.")
            self.banner_analyse.setText("Open Logs"); self.banner_download.hide(); self.banner.show()
        top = QHBoxLayout(); self.input = DropInput(); self.analyse_button = QPushButton("Analyse"); self.download_button = QPushButton("Download")
        self.input.setAccessibleName("Media URLs or search terms"); self.input.setMaximumHeight(54)
        self.input.setToolTip("Paste links or search terms, then Analyse to review playlist entries before downloading.")
        self.download_button.setProperty("primary", True)
        self.download_button.setToolTip("Analyse and download using the current options; review Spotify matches with Analyse first.")
        self.analyse_button.setDefault(True); self.analyse_button.clicked.connect(self.analyse)
        self.download_button.clicked.connect(self.download_input); self.input.textChanged.connect(self._input_changed)
        top.addWidget(self.input, 1); top.addWidget(self.analyse_button); top.addWidget(self.download_button)
        outer.addLayout(top)
        connection_row = QHBoxLayout(); connection_row.addWidget(QLabel("Connection:"))
        self.connection_selector = QComboBox(); self.connection_selector.addItems(["Direct / Normal Network", "System / Proton VPN", "Managed Tor", "External Tor", "Custom HTTP Proxy", "Custom SOCKS5 Proxy"]); self.connection_selector.setCurrentText(self.settings.connection_mode)
        self.connection_selector.setToolTip("Use the Mac's normal network connection.")
        self.connection_selector.currentTextChanged.connect(self._connection_changed)
        self.connection_status = StatusLabel("● Ready"); self.connection_test = QPushButton("Test"); self.connection_test.clicked.connect(self._test_connection)
        self.account_button = QPushButton("YouTube Account…"); self.account_button.clicked.connect(self.show_youtube_account)
        connection_row.addWidget(self.connection_selector); connection_row.addWidget(self.connection_test); connection_row.addStretch(); connection_row.addWidget(self.account_button); outer.addLayout(connection_row)
        self.connection_status.setTextFormat(Qt.TextFormat.PlainText); self.connection_status.setWordWrap(True)
        self.connection_status.setMinimumWidth(0); outer.addWidget(self.connection_status)
        self.analysis_progress = QProgressBar(); self.analysis_progress.setRange(0, 0); self.analysis_progress.hide(); outer.addWidget(self.analysis_progress)
        self.summary = QLabel("Enter a supported URL or search terms."); self.summary.setWordWrap(True); outer.addWidget(self.summary)
        self.analysis_diagnostics = QPushButton("View diagnostic details…"); self.analysis_diagnostics.clicked.connect(self._show_analysis_diagnostics)
        self.analysis_diagnostics.hide(); outer.addWidget(self.analysis_diagnostics, 0, Qt.AlignmentFlag.AlignLeft)
        self._analysis_error_details = ""
        self.preview_section = DisclosureSection("Media Preview", self.settings.playlist_preview_expanded)
        preview = self.preview_section
        preview_body = QWidget(); preview_layout = QHBoxLayout(preview_body)
        preview_scroll = QScrollArea(); preview_scroll.setWidgetResizable(True); preview_scroll.setWidget(preview_body)
        preview_scroll.setMinimumHeight(80)
        QVBoxLayout(preview.content).addWidget(preview_scroll)
        self.thumbnail = QLabel("No preview"); self.thumbnail.setFixedSize(160, 90); self.thumbnail.setAlignment(Qt.AlignmentFlag.AlignCenter); self.thumbnail.setStyleSheet("background: palette(midlight); border-radius: 6px;")
        self.preview_details = QLabel("Title\nChannel / artist\nDuration\nSource"); self.preview_details.setWordWrap(True)
        thumbnail_box = QVBoxLayout(); thumbnail_box.addWidget(self.thumbnail)
        self.thumbnail_progress = QProgressBar(); self.thumbnail_progress.setFixedWidth(160); self.thumbnail_progress.hide()
        thumbnail_box.addWidget(self.thumbnail_progress)
        preview_layout.addLayout(thumbnail_box); preview_layout.addWidget(self.preview_details, 1)
        self.playlist_filter = QLineEdit(); self.playlist_filter.setClearButtonEnabled(True)
        self.playlist_filter.setPlaceholderText("Filter analysed titles, artists or sources…")
        self.playlist_filter.setAccessibleName("Filter analysed playlist entries")
        self.playlist_filter.textChanged.connect(self._filter_playlist)
        filter_row = QWidget(); filter_layout = QHBoxLayout(filter_row); filter_layout.setContentsMargins(0, 0, 0, 0)
        self.inspect_button = QPushButton("Inspect Video…"); self.inspect_button.setEnabled(False)
        self.inspect_button.setToolTip("Load formats, audio languages and subtitles for the current row only")
        self.inspect_button.clicked.connect(self._inspect_current_video)
        filter_layout.addWidget(self.playlist_filter, 1); filter_layout.addWidget(self.inspect_button)
        outer.addWidget(filter_row)
        self.playlist_splitter = splitter = QSplitter(Qt.Orientation.Vertical)
        splitter.setChildrenCollapsible(False)
        self.item_table = MediaSelectionTable(0, 7)
        self.item_table.setMinimumHeight(180)
        self.item_table.setHorizontalHeaderLabels(["✓", "#", "Title", "Uploader / artist", "Duration", "Source", "Match"])
        self.item_table.horizontalHeader().setSectionResizeMode(2, QHeaderView.ResizeMode.Stretch)
        for column, width in ((0, 38), (1, 42), (3, 154), (4, 80), (5, 95), (6, 65)):
            self.item_table.setColumnWidth(column, width)
        self.item_table.setSelectionBehavior(QAbstractItemView.SelectionBehavior.SelectRows)
        self.item_table.setSelectionMode(QAbstractItemView.SelectionMode.ExtendedSelection)
        self.item_table.setEditTriggers(QAbstractItemView.EditTrigger.NoEditTriggers)
        self.item_table.itemChanged.connect(self._update_selection_count)
        self.item_table.checksChanged.connect(self._update_selection_count)
        self.item_table.currentCellChanged.connect(self._preview_current_item)
        polish_table(self.item_table)
        self.item_table.verticalHeader().setDefaultSectionSize(32)
        splitter.addWidget(self.item_table)
        settings_box = QWidget(); grid = QGridLayout(settings_box)
        grid.setSizeConstraint(QLayout.SizeConstraint.SetMinimumSize)
        self.quality = QComboBox(); self.quality.addItems(["Best", "2160p", "1440p", "1080p", "720p", "480p", "360p"]); self.quality.setCurrentText(self.settings.quality)
        self.compatibility = QComboBox(); self.compatibility.addItems(["macOS / QuickTime", "Universal", "Original / Best Available"]); self.compatibility.setCurrentText(self.settings.compatibility)
        self.container = QComboBox(); self.container.addItems(["Auto", "MP4", "MKV", "WebM"]); self.container.setCurrentText(self.settings.container)
        self.audio_format = QComboBox(); self.audio_format.addItems(["Original/best audio", "MP3", "M4A", "OPUS", "FLAC", "WAV"]); self.audio_format.setCurrentText(self.settings.audio_format)
        self.audio_bitrate = QComboBox(); self.audio_bitrate.addItems(["Auto", "128 kbps", "192 kbps", "256 kbps", "320 kbps"]); self.audio_bitrate.setCurrentText(self.settings.audio_bitrate)
        self.audio_language = QComboBox(); self.audio_language.addItem("Automatic / best available", ""); self.audio_language.setEnabled(False)
        self.audio_language.setToolTip("Only languages reported by inspected items appear. Required per video; unavailable languages fail that item. An explicit per-item audio stream overrides this batch requirement.")
        self.embed_thumb = QCheckBox("Embed thumbnail"); self.embed_thumb.setChecked(self.settings.embed_thumbnail)
        self.embed_meta = QCheckBox("Embed metadata"); self.embed_meta.setChecked(self.settings.embed_metadata)
        self.embed_chapters = QCheckBox("Embed chapters"); self.embed_chapters.setChecked(self.settings.embed_chapters)
        self.embed_subtitles = QCheckBox("Embed subtitles"); self.embed_subtitles.setChecked(self.settings.embed_subtitles)
        self.write_subtitles = QCheckBox("Keep external subtitle files"); self.write_subtitles.setChecked(self.settings.write_subtitles)
        self.keep_original = QCheckBox("Keep originals after conversion"); self.keep_original.setChecked(self.settings.keep_original)
        self.subtitle_language = QLineEdit(self.settings.subtitle_languages); self.subtitle_language.setMaximumWidth(120)
        self.subtitle_source = QComboBox(); self.subtitle_source.addItems(["Normal subtitles", "Normal + automatic captions", "Automatic captions only"]); self.subtitle_source.setCurrentText(self.settings.subtitle_source)
        self.verify_postprocessing = QCheckBox("Verify post-processing results"); self.verify_postprocessing.setChecked(self.settings.verify_postprocessing)
        self.folder = QLineEdit(self.settings.download_dir); choose = QPushButton("Choose Folder…"); choose.clicked.connect(self.choose_folder)
        self.template = QComboBox(); self.template.setEditable(True); self.template.addItems(["%(title)s.%(ext)s", "%(uploader)s - %(title)s.%(ext)s", "%(playlist_index)03d - %(title)s.%(ext)s"]); self.template.setCurrentText(self.settings.filename_template)
        grid.addWidget(QLabel("Compatibility"), 0, 0); grid.addWidget(self.compatibility, 0, 1); grid.addWidget(QLabel("Quality"), 0, 2); grid.addWidget(self.quality, 0, 3)
        self.more_options = QWidget(); more_grid = QGridLayout(self.more_options); more_grid.setContentsMargins(0, 0, 0, 0)
        for index, widget in enumerate([self.embed_thumb, self.embed_meta, self.embed_chapters, self.embed_subtitles, self.write_subtitles, self.keep_original]):
            more_grid.addWidget(widget, index // 2, index % 2)
        more_grid.addWidget(QLabel("Subtitle language"), 3, 0); more_grid.addWidget(self.subtitle_language, 3, 1)
        more_grid.addWidget(QLabel("Subtitle source"), 4, 0); more_grid.addWidget(self.subtitle_source, 4, 1)
        more_grid.addWidget(self.verify_postprocessing, 5, 0, 1, 2)
        more_grid.addWidget(QLabel("Filename"), 6, 0); more_grid.addWidget(self.template, 6, 1)
        more_grid.addWidget(QLabel("Container"), 7, 0); more_grid.addWidget(self.container, 7, 1)
        more_grid.addWidget(QLabel("Audio"), 8, 0); more_grid.addWidget(self.audio_format, 8, 1)
        more_grid.addWidget(QLabel("Bitrate"), 9, 0); more_grid.addWidget(self.audio_bitrate, 9, 1)
        more_grid.addWidget(QLabel("Required audio language"), 10, 0); more_grid.addWidget(self.audio_language, 10, 1)
        self.more_options.hide(); self.more_button = QToolButton(); self.more_button.setText("More Options ▾"); self.more_button.clicked.connect(self._toggle_more_options)
        grid.addWidget(QLabel("Folder"), 1, 0); grid.addWidget(self.folder, 1, 1, 1, 2); grid.addWidget(choose, 1, 3)
        grid.addWidget(self.more_button, 2, 0); grid.addWidget(self.more_options, 3, 0, 1, 4)
        self.options_section = DisclosureSection("Download Options · batch defaults", self.settings.playlist_options_expanded)
        options_layout = QVBoxLayout(self.options_section.content); options_layout.setContentsMargins(0, 0, 0, 0)
        options_scroll = QScrollArea(); options_scroll.setWidgetResizable(True); options_scroll.setWidget(settings_box)
        options_scroll.setMinimumHeight(160); options_scroll.setMaximumHeight(260)
        options_layout.addWidget(options_scroll)
        outer.insertWidget(outer.indexOf(filter_row), self.options_section)
        splitter.addWidget(preview)
        splitter.setStretchFactor(0, 4); splitter.setStretchFactor(1, 1)
        sizes = self.settings.playlist_panel_sizes
        if not isinstance(sizes, list) or len(sizes) != 2 or any(type(n) is not int or not 0 < n < 100000 for n in sizes):
            sizes = [650, 170]
        self._expanded_preview_sizes = list(sizes)
        splitter.setSizes(sizes)
        self.preview_section.toggle.toggled.connect(self._preview_visibility_changed)
        if not self.preview_section.toggle.isChecked():
            self.preview_section.setMaximumHeight(self.preview_section.sizeHint().height())
        outer.addWidget(splitter, 1)
        buttons = QHBoxLayout()
        select_all = QPushButton("Select All Visible"); select_none = QPushButton("Select None"); invert = QPushButton("Invert Visible")
        select_all.clicked.connect(lambda: self._select_items(True)); select_none.clicked.connect(lambda: self._select_items(False)); invert.clicked.connect(self._invert_items)
        self.add_button = QPushButton("Download Selected"); self.add_button.clicked.connect(self.enqueue_selected); self.add_button.setEnabled(False)
        self.add_button.setProperty("primary", True)
        buttons.addWidget(select_all); buttons.addWidget(select_none); buttons.addWidget(invert); buttons.addStretch(); buttons.addWidget(self.add_button)
        self.selection_count = QLabel("0 selected · 0 visible · 0 total"); self.selection_count.setWordWrap(True)
        outer.addLayout(buttons)
        self.activity_label = QLabel("Current activity: No active downloads"); outer.addWidget(self.activity_label)
        # Preserve control size hints rather than crushing the options inside a
        # vertical splitter on smaller screens. Selection actions stay in view.
        outer.removeItem(buttons); outer.removeWidget(self.activity_label)
        outer.setSizeConstraint(QLayout.SizeConstraint.SetMinimumSize)
        download_page = QWidget(); download_layout = QVBoxLayout(download_page); download_layout.setContentsMargins(0, 0, 0, 0)
        download_scroll = QScrollArea(); download_scroll.setWidgetResizable(True); download_scroll.setWidget(download_tab)
        download_layout.addWidget(download_scroll, 1)
        footer = QWidget(); footer_layout = QVBoxLayout(footer); footer_layout.setContentsMargins(22, 4, 22, 12)
        footer_layout.addWidget(self.selection_count); footer_layout.addLayout(buttons); footer_layout.addWidget(self.activity_label); download_layout.addWidget(footer)
        self.tabs.addTab(download_page, "Download")
        self.tabs.addTab(self._queue_tab(), "Queue"); self.tabs.addTab(self._history_tab(), "History")
        self.console_tab = self._console_tab(); self.tabs.addTab(self.console_tab, "Console")
        self.settings_panel = SettingsWindow(self.settings, self.managed_tor, self._apply_settings, self,
                                             self.runtime_manager, self.task_manager, embedded=True,
                                             account_callback=self._apply_account_choice,
                                             presentation_settings=lambda:self.settings)
        self.tabs.addTab(self.settings_panel, "Settings")
        self.tabs.currentChanged.connect(self._render_pending_history)
        self.provider_label = StatusLabel(); self.runtime_label = QLabel(); self.connection_bar_label = QLabel()
        self.statusBar().addPermanentWidget(self.provider_label); self.statusBar().addPermanentWidget(self.runtime_label); self.statusBar().addPermanentWidget(self.connection_bar_label)
        self.provider_label.setText("● PO provider: checking"); self.runtime_label.setText(f"● yt-dlp {self.runtime_manager.snapshot().version}"); self._refresh_connection_status()
        self.provider_check_timer = QTimer(self); self.provider_check_timer.setSingleShot(True); self.provider_check_timer.timeout.connect(self._update_provider_status); self.provider_check_timer.start(20)
        if self.settings.connection_mode == "External Tor":
            self.external_probe_timer = QTimer(self); self.external_probe_timer.setSingleShot(True); self.external_probe_timer.timeout.connect(self._probe_external_tor); self.external_probe_timer.start(30)

    def _queue_tab(self):
        widget = QWidget(); layout = QVBoxLayout(widget)
        layout.setContentsMargins(12, 18, 12, 16); layout.setSpacing(10)
        page_heading(layout, "Queue", "Track transfers, review warnings and manage retained downloads.")
        self.queue_empty = QLabel("No downloads yet. Add a URL on Download to get started."); self.queue_empty.setObjectName("muted"); self.queue_empty.setWordWrap(True); layout.addWidget(self.queue_empty)
        self.collections=CollectionControls(self)
        self.collections.filter_changed.connect(lambda:self._refresh_queue(filters_only=True))
        self.collections.clear_requested.connect(self._collection_clear_requested)
        self.collections.action_requested.connect(self.act_on_collection)
        layout.addWidget(self.collections)
        filter_row = QHBoxLayout(); filter_row.addWidget(QLabel("View:"))
        self.queue_filter = QComboBox(); self.queue_filter.addItems(["Media", "Torrents", "All"])
        self.queue_filter.currentTextChanged.connect(lambda *_:self._refresh_queue(filters_only=True)); filter_row.addWidget(self.queue_filter)
        filter_row.addWidget(QLabel("Status:"))
        self.queue_status_filter = QComboBox(); self.queue_status_filter.addItems(list(STATUS_GROUPS))
        self.queue_status_filter.setAccessibleName("Queue status filter")
        self.queue_status_filter.currentTextChanged.connect(lambda *_: self._refresh_queue(filters_only=True))
        filter_row.addWidget(self.queue_status_filter)
        self.queue_search = QLineEdit(); self.queue_search.setPlaceholderText("Search title, URL or destination")
        self.queue_search.setAccessibleName("Search queued jobs"); self.queue_search.setClearButtonEnabled(True)
        self.queue_search.setMinimumWidth(140)
        self.queue_search.textChanged.connect(lambda *_: self._refresh_queue(filters_only=True))
        filter_row.addWidget(self.queue_search, 1)
        layout.addLayout(filter_row)
        selection_row = QHBoxLayout(); self.queue_select_button = QToolButton(); self.queue_select_button.setText("Select")
        self.queue_select_button.setPopupMode(QToolButton.ToolButtonPopupMode.InstantPopup)
        self.queue_selection_menu = QMenu(self.queue_select_button); self.queue_select_button.setMenu(self.queue_selection_menu)
        self.queue_selection_actions = {}
        for scope, text in [("all", "All queue jobs (show all)"), ("filtered", "Filtered results"), ("visible", "Visible rows"), ("none", "None")]:
            self.queue_selection_actions[scope] = self.queue_selection_menu.addAction(text, lambda _checked=False, value=scope: self.select_queue(value))
        status_menu = self.queue_selection_menu.addMenu("By status in filtered results")
        for group in STATUS_GROUPS:
            if group != "All":
                self.queue_selection_actions[f"status:{group}"] = status_menu.addAction(group, lambda _checked=False, value=group: self.select_queue("status", value))
        selection_row.addWidget(self.queue_select_button)
        self.queue_counts = QLabel(); self.queue_counts.setAccessibleName("Queue selection counts"); selection_row.addWidget(self.queue_counts, 1)
        self.queue_clear_filters = QPushButton("Clear filters"); self.queue_clear_filters.clicked.connect(self.clear_queue_filters)
        selection_row.addWidget(self.queue_clear_filters); layout.addLayout(selection_row)
        self.job_banner = QWidget(); banner_layout = QVBoxLayout(self.job_banner); banner_layout.setContentsMargins(8, 8, 8, 8)
        self.job_banner_text = QLabel(); self.job_banner_text.setWordWrap(True); banner_layout.addWidget(self.job_banner_text)
        banner_actions = QHBoxLayout(); banner_layout.addLayout(banner_actions)
        for text, callback in [("Retry", self.retry_banner_job), ("View Details", self.view_job_details),
                               ("Open Console", self.view_job_console), ("Dismiss", self.job_banner.hide)]:
            button = QPushButton(text); button.clicked.connect(callback); banner_actions.addWidget(button)
        self.job_account_button = QPushButton("Account settings…"); self.job_account_button.clicked.connect(self.show_youtube_account)
        self.job_account_button.hide(); banner_actions.addWidget(self.job_account_button); banner_actions.addStretch()
        self.job_banner.setStyleSheet("background: palette(alternate-base); border-radius: 6px;")
        self.job_banner.hide(); layout.addWidget(self.job_banner)
        self.queue_table = QTableView()
        self.queue_model = QueueTableModel(self)
        self.queue_proxy = QueueFilterProxyModel(self)
        self.queue_proxy.setSourceModel(self.queue_model)
        self.queue_table.setModel(self.queue_proxy)
        self.queue_table.setItemDelegate(QueueProgressDelegate(self.queue_table))
        polish_table(self.queue_table)
        self.queue_table.horizontalHeader().setResizeContentsPrecision(100)
        self.queue_presentation=QueuePresentation(self.queue_table,self.queue_model,lambda:self.settings)
        filter_row.addWidget(self.queue_presentation.columns_button)
        self._queue_header_view = None
        self._queue_header_populated = False
        self.queue_table.setSelectionBehavior(QAbstractItemView.SelectionBehavior.SelectRows)
        self.queue_table.setSelectionMode(QAbstractItemView.SelectionMode.ExtendedSelection)
        self.queue_table.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu); self.queue_table.customContextMenuRequested.connect(self._queue_context_menu)
        self.queue_table.selectionModel().selectionChanged.connect(self._queue_selection_changed)
        layout.addWidget(self.queue_table)
        self.job_details = QPlainTextEdit(); self.job_details.setReadOnly(True); self.job_details.setMaximumHeight(155)
        self.job_details.setPlaceholderText("Select a job to view details")
        self.queue_details_section = DisclosureSection("Download details", self.settings.queue_details_expanded)
        details_layout = QVBoxLayout(self.queue_details_section.content); details_layout.setContentsMargins(0,0,0,0)
        details_layout.addWidget(self.job_details); layout.addWidget(self.queue_details_section)
        self.queue_details_section.toggle.toggled.connect(lambda expanded: setattr(self.settings, "queue_details_expanded", expanded))
        actions = QHBoxLayout()
        for text, callback in [("Pause", self.pause_selected), ("Resume", self.resume_selected), ("Cancel", self.cancel_selected), ("Retry", self.retry_selected)]:
            button = QPushButton(text); button.clicked.connect(callback); actions.addWidget(button)
        actions.addWidget(self.collections.clear_button)
        self.queue_more_button = QToolButton(); self.queue_more_button.setText("More actions")
        self.queue_more_button.setAccessibleName("More queue actions")
        self.queue_more_button.setPopupMode(QToolButton.ToolButtonPopupMode.InstantPopup)
        self.queue_more_menu = QMenu(self.queue_more_button); self.queue_more_button.setMenu(self.queue_more_menu)
        # Cocoa may omit QMenu sections entirely. The captured target must remain
        # visible before an action, rather than exist only as hidden metadata.
        self.queue_more_heading = self.queue_more_menu.addAction("Current collection")
        self.queue_more_heading.setEnabled(False)
        self.queue_more_actions = {}
        for key, text, callback in [
            ("retry_failed", "Retry failed", self.retry_failed),
            ("clear_cancelled", "Clear cancelled", lambda scope:self.clear_queue_status("Cancelled",scope)),
            ("clear_failed", "Clear failed", lambda scope:self.clear_queue_status("Failed",scope)),
            ("clear_collection", "Clear current collection", self.clear_collection),
            ("cancel_collection", "Cancel current collection", lambda scope:self.act_on_collection("Cancel",scope)),
        ]:
            item = self.queue_more_menu.addAction(text+"…"); self.queue_more_actions[key] = item
            item.triggered.connect(lambda _checked=False, item=item, callback=callback:callback(item.data()))
        self.queue_more_menu.addSeparator()
        for key, text, callback in [("restart_selected", "Restart selected…", self.restart_selected),
                                    ("clear_selected", "Clear selected…", self.remove_selected)]:
            item = self.queue_more_menu.addAction(text,callback); self.queue_more_actions[key] = item
        self.queue_more_menu.aboutToShow.connect(self._capture_queue_more_actions)
        actions.addWidget(self.queue_more_button)
        self.stop_queue_batch = QPushButton("Stop batch action"); self.stop_queue_batch.setEnabled(False)
        self.stop_queue_batch.clicked.connect(self.queue_batch.cancel); actions.addWidget(self.stop_queue_batch)
        actions.addStretch(); layout.addLayout(actions); return widget

    def _queue_context_menu(self, position):
        menu = QMenu(self.queue_table)
        for text, callback in [("Pause", self.pause_selected), ("Resume", self.resume_selected),
                               ("Cancel", self.cancel_selected), ("Retry", self.retry_selected),
                               ("Restart from Beginning", self.restart_selected),
                               ("View Details", self.view_job_details), ("View Warnings", self.view_job_warnings),
                               ("View Console", self.view_job_console), ("Copy Diagnostics", self.copy_job_diagnostics),
                               ("Open", self.open_selected), ("Reveal in Finder", self.reveal_selected),
                               ("Remove", self.remove_selected), ("Copy Magnet", self.copy_magnet),
                               ("Stop Seeding", self.stop_seeding)]:
            menu.addAction(text, callback)
        selected = self._selected_or_banner_job()
        if selected and selected.effective_connection == "Managed Tor":
            menu.addSeparator(); menu.addAction("New Tor Circuit", self.new_tor_circuit)
            menu.addAction("Retry with New Tor Circuit", self.retry_with_new_tor_circuit)
        if selected and selected.output_file and Path(selected.output_file).is_file():
            menu.addAction("Convert for macOS / QuickTime", self.convert_selected_for_macos)
            menu.addAction("Convert As…", lambda: self.open_video_converter(selected.output_file))
        try: menu.exec(self.queue_table.viewport().mapToGlobal(position))
        finally: menu.deleteLater()

    def _console_tab(self):
        widget = QWidget(); layout = QVBoxLayout(widget); controls = QHBoxLayout()
        layout.setContentsMargins(22, 18, 22, 16); layout.setSpacing(10)
        page_heading(layout, "Console", "Local, redacted diagnostics. Filter by source or inspect a selected job.")
        self.console_filter = QComboBox(); self.console_filter.addItems(
            ["All", "App", "yt-dlp", "ffmpeg", "Subtitles", "Thumbnail", "aria2", "Tor", "Warnings", "Errors"])
        self.console_filter.currentTextChanged.connect(self._refresh_console)
        self.console_job_label = QLabel("All jobs")
        self.console_job_label.setWordWrap(True); self.console_job_label.setMaximumWidth(240)
        all_jobs = QPushButton("All Jobs"); all_jobs.clicked.connect(self.clear_console_job_filter)
        self.console_autoscroll = QCheckBox("Auto-scroll"); self.console_autoscroll.setChecked(True)
        clear = QPushButton("Clear"); clear.clicked.connect(self.console_store.clear)
        copy_button = QPushButton("Copy"); copy_button.clicked.connect(
            lambda: QApplication.clipboard().setText(self.console_view.toPlainText()))
        save = QPushButton("Save Console…"); save.clicked.connect(self._save_console)
        open_logs = QPushButton("Open Logs Folder"); open_logs.clicked.connect(
            lambda: QDesktopServices.openUrl(QUrl.fromLocalFile(str(logs_dir()))))
        controls.addWidget(QLabel("Filter:")); controls.addWidget(self.console_filter); controls.addWidget(self.console_job_label); controls.addWidget(all_jobs); controls.addStretch()
        controls.addWidget(self.console_autoscroll)
        layout.addLayout(controls)
        actions = QHBoxLayout()
        for control in (clear, copy_button, save, open_logs): actions.addWidget(control)
        actions.addStretch(); layout.addLayout(actions)
        self.console_view = QPlainTextEdit(); self.console_view.setReadOnly(True)
        self.console_view.document().setMaximumBlockCount(10_000)
        self.console_view.setFont(QFontDatabase.systemFont(QFontDatabase.SystemFont.FixedFont)); layout.addWidget(self.console_view)
        self.console_store.event_added.connect(self._console_event_added)
        self.console_store.cleared.connect(self.console_view.clear)
        return widget

    def _console_event_added(self, event: ConsoleEvent):
        # ConsoleStore emits synchronously on the GUI thread after insertion.
        # Filter this event, not the entire retained history on every message.
        if not console_event_matches(event, self.console_filter.currentText(), self.console_job_filter): return
        self.console_view.appendPlainText(event.line)
        if self.console_autoscroll.isChecked():
            bar = self.console_view.verticalScrollBar(); bar.setValue(bar.maximum())

    def _refresh_console(self, *_):
        self.console_view.setPlainText(self.console_store.text(self.console_filter.currentText(), self.console_job_filter))

    def _save_console(self):
        target = QFileDialog.getSaveFileName(self, "Save Console", f"{DISPLAY_NAME} Console.txt", "Text files (*.txt)")[0]
        if target: Path(target).write_text(self.console_view.toPlainText() + "\n", encoding="utf-8")

    def _history_tab(self):
        widget = self.history_page = QWidget(); layout = QVBoxLayout(widget); filters = QHBoxLayout()
        layout.setContentsMargins(22, 18, 22, 16); layout.setSpacing(10)
        page_heading(layout, "History", "Find completed work and review output details from your local history.")
        self.history_search = QLineEdit(); self.history_search.setPlaceholderText("Search local history")
        self.history_filter = QComboBox(); self.history_filter.addItems(["All"] + [s.value for s in JobStatus])
        self.history_search.textChanged.connect(self._refresh_history); self.history_filter.currentTextChanged.connect(self._refresh_history)
        filters.addWidget(self.history_search); filters.addWidget(self.history_filter); layout.addLayout(filters)
        self.history_table = QTableWidget(0, 7); self.history_table.setHorizontalHeaderLabels(["Date", "Title", "Original URL", "Downloaded source", "Output file", "Format", "Status"])
        polish_table(self.history_table)
        self.history_table.setEditTriggers(QAbstractItemView.EditTrigger.NoEditTriggers)
        self.history_empty = QLabel("No history yet."); self.history_empty.setObjectName("muted"); layout.addWidget(self.history_empty)
        self.history_table.setSelectionBehavior(QAbstractItemView.SelectionBehavior.SelectRows)
        self.history_table.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu); self.history_table.customContextMenuRequested.connect(self._history_context_menu)
        self.history_table.horizontalHeader().setSectionResizeMode(1, QHeaderView.ResizeMode.Stretch); layout.addWidget(self.history_table)
        return widget

    def _build_menu(self):
        file_menu = self.menuBar().addMenu("File")
        new = QAction("New Download", self); new.setShortcut("Meta+N"); new.triggered.connect(lambda: (self.tabs.setCurrentIndex(0), self.input.setFocus()))
        open_torrent = QAction("Open Torrent…", self); open_torrent.triggered.connect(self.open_torrent)
        convert_video = QAction("Convert Media…", self); convert_video.triggered.connect(self.open_video_converter)
        folder = QAction("Open Downloads Folder", self); folder.triggered.connect(lambda: QDesktopServices.openUrl(QUrl.fromLocalFile(self.folder.text())))
        quit_action = QAction("Quit", self); quit_action.setShortcut("Meta+Q"); quit_action.triggered.connect(self.close)
        file_menu.addActions([new, open_torrent, convert_video, folder]); file_menu.addSeparator(); file_menu.addAction(quit_action)
        edit = self.menuBar().addMenu("Edit"); preferences = QAction("Settings…", self); preferences.setShortcut("Meta+,"); preferences.setMenuRole(QAction.MenuRole.PreferencesRole); preferences.triggered.connect(self.show_preferences); edit.addAction(preferences)
        view = self.menuBar().addMenu("View")
        self.fullscreen_action = QAction("Full Screen", self); self.fullscreen_action.setCheckable(True)
        self.fullscreen_action.setShortcut("Ctrl+Meta+F" if sys.platform == "darwin" else "F11")
        self.fullscreen_action.triggered.connect(lambda enabled: self.showFullScreen() if enabled else self.showNormal())
        view.addAction(self.fullscreen_action)
        downloads = self.menuBar().addMenu("Downloads")
        pause_all = QAction("Pause All", self); pause_all.triggered.connect(self.pause_all)
        resume_all = QAction("Resume All", self); resume_all.triggered.connect(self.resume_all)
        clear = QAction("Clear Completed", self); clear.triggered.connect(self.clear_completed); downloads.addActions([pause_all, resume_all, clear])
        help_menu = self.menuBar().addMenu("Help")
        about = QAction(f"About {DISPLAY_NAME}", self)
        about.triggered.connect(lambda: QMessageBox.about(
            self, f"About {DISPLAY_NAME}", f"{DISPLAY_NAME} {__version__}\nDownloads media the user is authorised to save."
            "\nSpotify links are matched to supported sources; Spotify audio is never decrypted.",
        ))
        versions = QAction("Component Status", self); versions.triggered.connect(self.show_component_status)
        provider = QAction("bgutil Provider Status", self); provider.triggered.connect(self.show_provider_status)
        logs = QAction("Open Logs Folder", self); logs.triggered.connect(lambda: QDesktopServices.openUrl(QUrl.fromLocalFile(str(logs_dir()))))
        help_menu.addActions([about, versions, provider, logs])

    def show_provider_status(self):
        QMessageBox.information(self, "PO-token provider", self.provider_label.toolTip() or self.provider_label.text())

    def _toggle_more_options(self):
        visible = not self.more_options.isVisible()
        self.more_options.setVisible(visible)
        self.more_button.setText("More Options ▴" if visible else "More Options ▾")

    def _input_changed(self):
        self._inspection_generation += 1
        self.analysis_diagnostics.hide(); self._analysis_error_details = ""
        count = len(split_input(self.input.toPlainText()))
        if not self.analysis_task_id:
            self.analyse_button.setText("Analyse All" if count > 1 else "Analyse")
        self.download_button.setText("Download All" if count > 1 else "Download")
        current = self.input.toPlainText().strip()
        if self.displayed_input and current != self.displayed_input:
            self.analysis_stale = True
            self.add_button.setEnabled(False)
            self.inspect_button.setEnabled(False)
            self.summary.setText("Input changed — analyse the new URL.")

    def _connection_changed(self, mode: str):
        self._inspection_generation += 1
        self.settings.connection_mode = mode
        if hasattr(self, "settings_panel"):
            self.settings_panel.working.connection_mode = mode
            self.settings_panel.connection.blockSignals(True); self.settings_panel.connection.setCurrentText(mode); self.settings_panel.connection.blockSignals(False)
        self.settings_store.save(self.settings)
        if mode == "Managed Tor" and self.settings.managed_tor_auto_start and self.managed_tor.state in {"Stopped", "Failed"}:
            self.managed_tor.start()
        if mode == "External Tor":
            self._probe_external_tor()
        tooltips = {
            "Direct / Normal Network": "Use the Mac's normal network connection.",
            "System / Proton VPN": "Use macOS networking. If Proton VPN is connected, downloads use that VPN.",
        }
        self.connection_selector.setToolTip(tooltips.get(mode, "Use the selected proxy connection for new media jobs."))
        self._refresh_connection_status()

    def _refresh_connection_status(self):
        if not hasattr(self, "connection_status"):
            return
        mode = self.settings.connection_mode
        if mode == "Managed Tor":
            for message in self.managed_tor.drain_logs():
                self.console_store.append("TOR", message)
            state = self.managed_tor.state
            text = f"Managed Tor • {state}"
            if self.managed_tor.port: text += f" • SOCKS 127.0.0.1:{self.managed_tor.port}"
            if self.managed_tor.control_port: text += f" • Control 127.0.0.1:{self.managed_tor.control_port}"
            if self.managed_tor.bootstrap_percent: text += f" • Bootstrap {self.managed_tor.bootstrap_percent}%"
            good = state == "Connected"
            unknown = state.startswith("Bootstrapping") or state == "Starting"
            if good and not self.managed_tor.current_exit_ip and not self.task_manager.active_ids("tor-exit-probe"):
                runtime = self.runtime_manager.snapshot()
                self.task_manager.start("tor-exit-probe", lambda _cancel, _progress, t=self.managed_tor, r=runtime: _managed_tor_diagnostics(t, r),
                                        on_result=self._connection_test_ready)
        elif mode == "External Tor":
            text, good, unknown = ((f"External Tor • Connected • {self.external_tor_port}", True, False)
                                   if self.external_tor_port else ("External Tor • Not running / not tested", False, True))
        elif mode == "System / Proton VPN":
            text, good, unknown = "System network", True, False
        elif mode == "Direct / Normal Network":
            text, good, unknown = "Ready", True, False
        else:
            configured = bool((self.settings.http_proxy_host and self.settings.http_proxy_port)
                              if mode == "Custom HTTP Proxy" else
                              (self.settings.socks_proxy_host and self.settings.socks_proxy_port))
            text, good, unknown = ("Configured" if configured else "Proxy details required"), configured, not configured
        self.connection_status.setText(f"● {text}")
        self.connection_status.set_tone("success" if good else "warning" if unknown else "error")
        compact = f"Tor {self.managed_tor.port}" if mode == "Managed Tor" and self.managed_tor.port else mode.replace(" / Normal Network", "")
        self.connection_bar_label.setText(f"● {compact}")
        tor_state = f"{mode}:{text}"
        if mode in {"Managed Tor", "External Tor"} and tor_state != getattr(self, "_last_tor_console_state", ""):
            self._last_tor_console_state = tor_state; self.console_store.append("TOR", text)

    def _test_connection(self):
        if self.settings.connection_mode == "External Tor" and not self.external_tor_port:
            self._probe_external_tor(); return
        try:
            proxy = self._proxy()
        except (ValueError, ConnectionError) as error:
            self._connection_test_ready(("unavailable", str(error))); return
        runtime = self.runtime_manager.snapshot()
        self.connection_test.setEnabled(False); self.connection_status.setText("● Testing…")
        operation = (lambda _cancel, _progress, t=self.managed_tor, r=runtime: _managed_tor_diagnostics(t, r)) if self.settings.connection_mode == "Managed Tor" else (
            lambda _cancel, _progress, p=proxy, r=runtime: test_media_connection(p, r))
        self.task_manager.start("connection-test", operation,
                                on_result=self._connection_test_ready, on_error=self._connection_test_error,
                                on_finished=self._connection_test_finished)

    def _connection_test_ready(self, result: object):
        state, detail, *extra = result
        if extra and extra[0]: self.managed_tor.current_exit_ip = str(extra[0])
        good = state in {"available", "internet_working"}
        if self.settings.connection_mode == "Managed Tor": self.tor_internet_state = state
        self.connection_status.setText(f"● {'Connected' if good else 'Failed'} — {detail}")
        self.connection_status.set_tone("success" if good else "error")
        self.console_store.append("TOR" if self.settings.connection_mode in {"Managed Tor", "External Tor"} else "APP",
                                  detail, level="info" if good else "warning")

    def _connection_test_error(self, message: str, _details: str):
        self._connection_test_ready(("unavailable", message))

    def _connection_test_finished(self, _task_id: str):
        self.connection_test.setEnabled(True)

    def new_tor_circuit(self):
        if self.settings.connection_mode != "Managed Tor" or not self.managed_tor.proxy_url:
            QMessageBox.warning(self, "New Tor Circuit", "Managed Tor must be connected first."); return
        self.console_store.append("TOR", "Requesting NEWNYM")
        runtime = self.runtime_manager.snapshot()
        self.task_manager.start("tor-circuit", lambda _cancel, _progress, t=self.managed_tor, r=runtime: _rotate_managed_tor(t, r),
                                on_result=self._tor_circuit_ready, on_error=self._tor_circuit_error)

    def retry_with_new_tor_circuit(self):
        if self._queue_action_blocked(): return
        job = self._selected_or_banner_job()
        if not job: return
        self._pending_circuit_retry_job = job.id
        self.new_tor_circuit()

    def _tor_circuit_ready(self, result: object):
        if not isinstance(result, dict): return
        previous, current = str(result.get("previous_exit_ip") or ""), str(result.get("current_exit_ip") or "")
        changed = result.get("changed")
        self.console_store.append("TOR", f"Previous exit: {previous or 'Unknown'}; new exit: {current or 'Unknown'}; "
                                  f"changed: {'Yes' if changed else 'No' if changed is False else 'Unknown'}")
        if job_id := getattr(self, "_pending_circuit_retry_job", ""):
            self._pending_circuit_retry_job = ""
            if job := self.jobs.get(job_id):
                job.tor_previous_exit_ip = previous; job.tor_current_exit_ip = current
                job.tor_circuit_changed = changed if isinstance(changed, bool) else None
                job.tor_last_circuit_change = str(result.get("last_circuit_change") or "")
                self._resume([job])
        self._refresh_selected_job_details()

    def _tor_circuit_error(self, message: str, _details: str):
        self._pending_circuit_retry_job = ""
        self.console_store.append("TOR", f"NEWNYM failed: {message}", level="error")
        QMessageBox.warning(self, "New Tor Circuit", message)

    def _probe_external_tor(self):
        self.connection_status.setText("● External Tor • Detecting…")
        self.task_manager.start("connection-test", lambda _cancel, _progress: detect_tor(),
                                on_result=self._external_tor_ready)

    def _external_tor_ready(self, result):
        available, port = result
        self.external_tor_port = port if available else None
        text = f"External Tor • Connected • {port}" if available else "External Tor • Not running"
        self.connection_status.setText(f"● {text}")
        self.connection_status.set_tone("success" if available else "error")

    def _use_banner_analyse(self):
        if self.previous_crash and "did not close" in self.banner_text.text():
            QDesktopServices.openUrl(QUrl.fromLocalFile(str(logs_dir()))); return
        if getattr(self, "_banner_url", ""):
            self.input.setPlainText(self._banner_url); self.banner.hide(); self.analyse()

    def _use_banner_download(self):
        if getattr(self, "_banner_url", ""):
            self.input.setPlainText(self._banner_url); self.banner.hide(); self.download_input()

    def _check_clipboard(self):
        if not self.settings.clipboard_url_detection or self.previous_crash and self.banner.isVisible():
            return
        value = QApplication.clipboard().text().strip()
        if value == getattr(self, "_last_clipboard", ""):
            return
        self._last_clipboard = value
        if value.startswith("magnet:?") or value.startswith(("http://", "https://")):
            self._banner_url = value
            self.banner_text.setText(f"{input_kind(value).replace('_', ' ').title()} link detected")
            self.banner_analyse.setText("Analyse"); self.banner_download.show(); self.banner.show()

    def _show_settings_warning(self):
        QMessageBox.warning(self, "Settings recovered", self.settings_store.last_warning)

    def _refresh_activity(self):
        if not hasattr(self, "activity_label"):
            return
        media = sum(1 for job_id in self.active if self.jobs.get(job_id) and self.jobs[job_id].kind == "media")
        torrents = sum(1 for job_id in self.active if self.jobs.get(job_id) and self.jobs[job_id].kind == "torrent")
        self.activity_label.setText(f"Current activity: {media} media download(s), {torrents} torrent(s)" if media or torrents else "Current activity: No active downloads")

    def _proxy(self) -> str | None:
        mode = self.settings.connection_mode
        if mode == "Custom HTTP Proxy":
            host, port, username, kind = self.settings.http_proxy_host, self.settings.http_proxy_port, self.settings.http_proxy_username, "http"
        elif mode == "Custom SOCKS5 Proxy":
            host, port, username, kind = self.settings.socks_proxy_host, self.settings.socks_proxy_port, self.settings.socks_proxy_username, "socks"
        else:
            host, port, username, kind = self.settings.proxy_host, self.settings.proxy_port, self.settings.proxy_username, "legacy"
        if self.settings.connection_mode == "External Tor":
            port = self.external_tor_port or 9150
            if not self.external_tor_port:
                raise ConnectionError("External Tor is not running on 127.0.0.1:9150 or :9050.")
            host = host or "127.0.0.1"
        elif self.settings.connection_mode == "Managed Tor":
            if not self.managed_tor.proxy_url:
                if self.settings.managed_tor_auto_start and self.managed_tor.state in {"Stopped", "Failed"}:
                    self.managed_tor.start()
                raise ConnectionError(f"Managed Tor is {self.managed_tor.state}. Wait until bootstrap reaches 100%.")
            host, port = "127.0.0.1", self.managed_tor.port
        password = ""
        if username:
            account = f"{kind}:{username}"
            if account not in self.proxy_passwords:
                self.proxy_passwords[account] = load_proxy_password(account) or load_proxy_password(username)
            password = self.proxy_passwords[account]
        return ProxyConfig(self.settings.connection_mode, host, port, username, password).url()

    @Slot()
    def analyse(self):
        if self.analysis_task_id:
            self.task_manager.cancel(self.analysis_task_id)
            self.analyse_button.setText("Cancelling…")
            return
        values = split_input(self.input.toPlainText())
        if not values:
            QMessageBox.information(self, "Analyse", "Enter at least one URL or search term."); return
        self._start_analysis(values, "preview", self._current_options())

    def download_input(self):
        values = split_input(self.input.toPlainText())
        if not values:
            QMessageBox.information(self, "Download", "Enter at least one URL or search term."); return
        current = self.input.toPlainText().strip()
        if self.items and not self.analysis_stale and self.displayed_input == current:
            self.enqueue_selected(); return
        options = self._current_options()
        for value in values:
            self._start_analysis([value], "download", copy.deepcopy(options))

    def _start_analysis(self, values: list[str], purpose: str, options: DownloadOptions):
        if (any(input_kind(value) != "torrent" for value in values)
                and self.settings.connection_mode == "Managed Tor" and not self.managed_tor.proxy_url):
            if self.managed_tor.state in {"Stopped", "Failed"}:
                self.managed_tor.start()
            wait_id = f"analysis-{uuid4()}"
            context = AnalysisContext(wait_id, "\n".join(values), purpose, options,
                                      input_types=tuple(input_kind(value) for value in values))
            self.analysis_contexts[wait_id] = context
            if purpose == "preview":
                self.analysis_task_id = wait_id; self.analyse_button.setText("Cancel Analysis"); self.analysis_progress.show()
            tor = self.managed_tor; payload = (list(values), purpose, copy.deepcopy(options))
            operation = lambda cancel, progress, t=tor, p=payload: _wait_for_tor_operation(t, p, cancel, progress)
            self.task_manager.start("analysis", operation, task_id=wait_id,
                                    on_result=self._tor_analysis_ready, on_error=self._show_worker_error,
                                    on_progress=self._analysis_progress, on_finished=self._analysis_finished)
            return
        try: proxy = None if all(input_kind(value) == "torrent" for value in values) else self._proxy()
        except (ValueError, ConnectionError) as error: QMessageBox.warning(self, "Connection", str(error)); return
        analysis_id = f"analysis-{uuid4()}"
        original = "\n".join(values)
        context = AnalysisContext(analysis_id, original, purpose, options,
                                  input_types=tuple(input_kind(value) for value in values))
        settings = copy.deepcopy(self.settings); runtime = self.runtime_manager.snapshot()
        operation = lambda cancel, progress, v=list(values), p=proxy, s=settings, r=runtime, c=context: _analysis_operation(v, p, s, r, c, cancel, progress)
        self.analysis_contexts[analysis_id] = context
        if purpose == "preview":
            self.analysis_task_id = analysis_id
            self.items = []; self.torrent_context = None; self.item_table.setRowCount(0)
            self.analyse_button.setText("Cancel Analysis"); self.analysis_progress.show(); self.summary.setText("Connecting…")
        self.task_manager.start("analysis", operation, task_id=analysis_id,
                                on_result=self._analysis_ready, on_error=self._show_worker_error,
                                on_progress=self._analysis_progress, on_finished=self._analysis_finished)

    def _tor_analysis_ready(self, payload: object):
        values, purpose, options = payload
        self._start_analysis(values, purpose, options)

    def _analysis_progress(self, status: object):
        self.summary.setText(str(status))
        self.console_store.append("APP", str(status))

    def _analysis_finished(self, task_id: str):
        self.analysis_contexts.pop(task_id, None)
        if self.analysis_task_id == task_id:
            self.analysis_task_id = ""
            self.analyse_button.setText("Analyse All" if len(split_input(self.input.toPlainText())) > 1 else "Analyse")
            self.analysis_progress.hide()

    def _analysis_ready(self, payload):
        context: AnalysisContext = payload["context"]
        items = payload["items"]
        if context.purpose == "download":
            self._enqueue_payload(items, payload.get("torrent"), context.options)
            return
        if self.input.toPlainText().strip() != context.original_input.strip():
            self.summary.setText("Input changed — analyse the new URL.")
            return
        self.displayed_input = context.original_input.strip(); self.analysis_stale = False
        self._inspection_generation += 1; self._item_overrides.clear()
        self.torrent_context = payload.get("torrent")
        self.items = items
        self._refresh_audio_languages(preserve_missing=False)
        self.item_table.blockSignals(True)
        self.item_table.clearContents(); self.item_table.setRowCount(len(items))
        if self.torrent_context:
            self.item_table.setHorizontalHeaderLabels(["✓", "#", "Filename", "Path", "Size", "Source", "Match"])
        else:
            self.item_table.setHorizontalHeaderLabels(["✓", "#", "Title", "Uploader / artist", "Duration", "Source", "Match"])
        for row, item in enumerate(items):
            check = QTableWidgetItem(); check.setFlags(check.flags() | Qt.ItemFlag.ItemIsUserCheckable); check.setCheckState(Qt.CheckState.Checked if item.selected else Qt.CheckState.Unchecked)
            measure = human_bytes(item.file_size) if self.torrent_context else human_duration(item.duration)
            cells = [check, QTableWidgetItem(str(item.playlist_index or row + 1)), QTableWidgetItem(item.title), QTableWidgetItem(item.uploader), QTableWidgetItem(measure), QTableWidgetItem(item.source), QTableWidgetItem(f"{item.confidence:.0f}%" if item.confidence is not None else "—")]
            for column, cell in enumerate(cells): self.item_table.setItem(row, column, cell)
        self.item_table.blockSignals(False)
        self._filter_playlist()
        if self.torrent_context:
            privacy = "Private" if self.torrent_context.is_private else "Public"
            self.summary.setText(f"{self.torrent_context.name} — {human_bytes(self.torrent_context.total_size)}, {len(self.torrent_context.files)} file(s), {self.torrent_context.tracker_count} tracker(s), {privacy}. BitTorrent uses Direct or System / Proton VPN only.")
            self.add_button.setText("Download Selected Torrent Files")
        else:
            source_count = len({item.source for item in items})
            self.summary.setText(f"Found {len(items)} item{'s' if len(items) != 1 else ''} from {source_count} source{'s' if source_count != 1 else ''}. Review matches, then download selected items.")
            self.add_button.setText("Download Selected Matches")
        authentication = payload.get("authentication") or []
        fallback = next((value for value in authentication if value.endswith("-> None") and not value.startswith("Auto")), "")
        if fallback:
            self.statusBar().showMessage(f"Authentication fallback: {fallback}", 10_000)
        self._update_selection_count()
        if items:
            self._preview_current_item(0)
        else:
            self._clear_thumbnail_preview(); self.preview_details.setText("No analysed items")

    def _preview_current_item(self, row: int, *_):
        if not 0 <= row < len(self.items): return
        item = self.items[row]
        self._preview_item_row = row
        self.preview_details.setText(
            f"{item.title}\n{item.uploader or 'Unknown channel / artist'}\n{human_duration(item.duration)}\n"
            f"{item.source or 'Unknown source'}\n"
            f"Subtitles reported: {', '.join(friendly_language(code) for code in item.available_subtitles) or 'Not reported'}\n"
            f"Automatic captions reported: {', '.join(friendly_language(code) for code in item.automatic_captions) or 'Not reported'}")
        self._clear_thumbnail_preview()
        if item.thumbnail and self.preview_section.toggle.isChecked(): self._start_thumbnail_preview(item)

    def _preview_visibility_changed(self, expanded: bool):
        if expanded:
            self.preview_section.setMaximumHeight(16777215)
            self.playlist_splitter.setSizes(getattr(self, "_expanded_preview_sizes", [650, 170]))
            self._preview_current_item(getattr(self, "_preview_item_row", 0))
        else:
            self._expanded_preview_sizes = self.playlist_splitter.sizes()
            self.preview_section.setMaximumHeight(self.preview_section.sizeHint().height())
            self._clear_thumbnail_preview()

    def _clear_thumbnail_preview(self):
        previous = getattr(self, "_thumbnail_worker_id", "")
        self.thumbnail_task_id = ""
        self._pending_thumbnail_item = None
        if previous: self.task_manager.cancel(previous)
        self.thumbnail.setPixmap(QPixmap()); self.thumbnail.setText("No thumbnail")
        self.thumbnail_progress.hide()

    def _filter_playlist(self, *_):
        query = self.playlist_filter.text().strip().casefold()
        for row, item in enumerate(self.items):
            text = " ".join((item.title, item.uploader, item.source, str(item.playlist_index or row + 1))).casefold()
            self.item_table.setRowHidden(row, bool(query and query not in text))
        self._update_selection_count()

    def _update_selection_count(self, *_):
        selected = visible = 0
        for row, item in enumerate(self.items):
            cell = self.item_table.item(row, 0)
            if cell is None: continue
            item.selected = cell.checkState() == Qt.CheckState.Checked
            selected += item.selected
            visible += not self.item_table.isRowHidden(row)
        self.selection_count.setText(f"{selected} selected · {visible} visible · {len(self.items)} total")
        if self._item_overrides: self.selection_count.setText(self.selection_count.text() + f" · {len(self._item_overrides)} item override(s)")
        self.add_button.setEnabled(bool(selected) and not self.analysis_stale)
        self.inspect_button.setEnabled(bool(visible) and not self.torrent_context and not self.analysis_stale and not self._inspection_busy)

    def _inspect_current_video(self):
        if self._inspection_busy or self.analysis_stale or self.torrent_context: return
        row = self.item_table.currentRow()
        if row < 0 or self.item_table.isRowHidden(row):
            row = next((r for r in range(len(self.items)) if not self.item_table.isRowHidden(r)), -1)
        if row < 0: return
        item = self.items[row]
        try: proxy = self._proxy()
        except (ValueError, ConnectionError):
            self.statusBar().showMessage("Inspection unavailable — selected connection is not ready. Test Network and retry.", 15000); return
        settings, runtime = copy.deepcopy(self.settings), self.runtime_manager.snapshot()
        generation = self._inspection_generation
        self._inspection_busy = True; self.inspect_button.setEnabled(False)
        self.statusBar().showMessage("Inspecting one video with the selected authentication and connection…")
        def inspect(_cancel, _progress):
            try:
                items, effective = analyse_with_authentication(item.source_url, proxy, settings.provider_base_url,
                    settings.provider_server_home, settings.authentication_mode, settings.cookies_browser,
                    settings.browser_profile, settings.cookies_file, runtime, single_video=True)
                if len(items) != 1: raise ValueError("No playable formats")
                return generation, item, runtime.version, runtime.source, items[0].inspection, effective, ""
            except Exception as error:
                from .job_diagnostics import classify_failure
                return generation, item, runtime.version, runtime.source, None, "", classify_failure(error)["code"]
        self.task_manager.start("media-inspection", inspect, on_result=self._inspection_ready, on_finished=self._inspection_finished)

    def _inspection_ready(self, payload):
        generation, item, version, source, details, effective, error = payload
        runtime = self.runtime_manager.snapshot()
        if generation != self._inspection_generation or (version, source) != (runtime.version, runtime.source) or not any(current is item for current in self.items):
            self.statusBar().showMessage("Inspection discarded — input, authentication, connection or runtime changed. Inspect again.", 15000); return
        if details is None:
            self.statusBar().showMessage(f"Inspection failed — {error}. Check authentication, runtime and provider, then retry.", 15000); return
        from .media_details_dialog import MediaDetailsDialog
        item.inspection = details
        self._refresh_audio_languages()
        if self.media_details_dialog is not None: self.media_details_dialog.close()
        def apply(values):
            active_runtime = self.runtime_manager.snapshot()
            if generation != self._inspection_generation or (version, source) != (active_runtime.version, active_runtime.source) or self.analysis_stale or not any(current is item for current in self.items):
                raise ValueError("Source changed")
            if values is None: self._item_overrides.pop(id(item), None)
            else: self._item_overrides[id(item)] = dict(values)
            self._update_selection_count()
        self.media_details_dialog = MediaDetailsDialog(item.title, details, self._current_options(),
            self._item_overrides.get(id(item), {}), apply, self)
        self.media_details_dialog.finished.connect(self._media_details_finished)
        self.media_details_dialog.status.setText(f"Inspected {datetime.now(timezone.utc).isoformat(timespec='seconds')} · yt-dlp {version} · Authentication: {effective}. Not a sign-in or transfer guarantee.")
        self.media_details_dialog.show()
        self.statusBar().showMessage("Inspection ready — review formats and apply choices to this item, or keep batch defaults.", 15000)

    def _media_details_finished(self, _result):
        dialog = self.sender()
        if self.media_details_dialog is dialog: self.media_details_dialog = None
        dialog.deleteLater()

    def _inspection_finished(self, *_):
        self._inspection_busy = False
        self._update_selection_count()

    def _start_thumbnail_preview(self, item: MediaItem):
        previous = getattr(self, "_thumbnail_worker_id", "")
        if previous:
            self.task_manager.cancel(previous)
            self.thumbnail_task_id = ""
            self._pending_thumbnail_item = copy.deepcopy(item)
            self.thumbnail.setText("Waiting for previous thumbnail request to stop…")
            self.thumbnail_progress.setRange(0, 0); self.thumbnail_progress.show()
            return
        task_id = f"thumbnail-preview-{uuid4()}"; self.thumbnail_task_id = task_id
        self.thumbnail.setPixmap(QPixmap()); self.thumbnail.setText("Loading thumbnail…")
        self.thumbnail_progress.setRange(0, 0); self.thumbnail_progress.show()
        self.console_store.append("THUMBNAIL", "Loading preview thumbnail")
        try: proxy = self._proxy()
        except (ValueError, ConnectionError):
            self.thumbnail_task_id = ""; self.thumbnail_progress.hide()
            self._thumbnail_error("Selected connection unavailable; thumbnail was not fetched.", "")
            return
        runtime = self.runtime_manager.snapshot()
        def operation(_cancel, report, u=item.thumbnail, h=dict(item.thumbnail_headers), p=proxy, r=runtime, identity=task_id):
            try:
                path = fetch_thumbnail(u, h, lambda value: report({"thumbnail_progress": value, "thumbnail_task_id": identity}), p, r,
                                       cancel_event=_cancel)
            except Exception:
                path = None
            return identity, path
        self._thumbnail_worker_id = task_id
        self.task_manager.start("thumbnail-preview", operation, task_id=task_id,
                                on_result=self._thumbnail_delivered, on_progress=self._thumbnail_progress_ready,
                                on_finished=self._thumbnail_finished)

    def _thumbnail_delivered(self, payload):
        task_id, path = payload
        if task_id != getattr(self, "thumbnail_task_id", ""): return
        if path is None: self._thumbnail_error("Thumbnail could not be loaded; retry the selected item.", "")
        else: self._thumbnail_ready(path)

    def _thumbnail_progress_ready(self, payload: object):
        if not isinstance(payload, dict) or "thumbnail_progress" not in payload: return
        if payload.get("thumbnail_task_id", getattr(self, "thumbnail_task_id", "")) != getattr(self, "thumbnail_task_id", ""): return
        value = payload["thumbnail_progress"]
        if value is None: self.thumbnail_progress.setRange(0, 0)
        else:
            self.thumbnail_progress.setRange(0, 100); self.thumbnail_progress.setValue(int(value))
            self.thumbnail.setText(f"Loading thumbnail…\n{int(value)}%")

    def _thumbnail_ready(self, path: object):
        pixmap = QPixmap(str(path))
        if pixmap.isNull(): self._thumbnail_error("Thumbnail image could not be decoded", ""); return
        self.thumbnail.setText(""); self.thumbnail.setPixmap(
            pixmap.scaled(self.thumbnail.size(), Qt.AspectRatioMode.KeepAspectRatio, Qt.TransformationMode.SmoothTransformation))
        self.console_store.append("THUMBNAIL", "Preview thumbnail loaded")

    def _thumbnail_error(self, message: str, _details: str):
        self.thumbnail.setPixmap(QPixmap()); self.thumbnail.setText("Thumbnail\nunavailable")
        self.console_store.append("THUMBNAIL", message, level="warning")

    def _thumbnail_finished(self, task_id: str):
        if getattr(self, "_thumbnail_worker_id", "") == task_id:
            self._thumbnail_worker_id = ""
        if getattr(self, "thumbnail_task_id", "") == task_id:
            self.thumbnail_task_id = ""; self.thumbnail_progress.hide()
        pending = getattr(self, "_pending_thumbnail_item", None)
        self._pending_thumbnail_item = None
        if pending is not None and not self._closing and self.preview_section.toggle.isChecked():
            self._start_thumbnail_preview(pending)

    def _show_worker_error(self, message: str, details: str):
        from .logging_setup import redact_secrets
        message, details = redact_secrets(message), redact_secrets(details)
        if requires_authentication(message):
            result = connection_failure(message)
            self.summary.setText(result.message)
            youtube = any("youtube.com" in value or "youtu.be" in value or value == ":ytwatchlater" for value in split_input(self.input.toPlainText()))
            self.account_button.setText("Reconnect YouTube…" if youtube else "Authentication settings…")
            self._analysis_error_details = re.sub(r"(?im)^.*(?:cookie|authorization|password|token|signature).*$", "[Sensitive diagnostic line omitted]", message + "\n\n" + details)
            self.analysis_diagnostics.show()
            self.console_store.append("ERROR", result.message, level="error")
            return  # Never offer an unauthenticated format retry for private errors.
        self.console_store.append("ERROR", message, level="error")
        self.summary.setText("Analysis failed")
        if "format" in message.casefold() and any(term in message.casefold() for term in ("not available", "compatible")):
            box = QMessageBox(QMessageBox.Icon.Warning, "No compatible format",
                              "No compatible format was found with the current settings.", parent=self)
            best = box.addButton("Try Best Available", QMessageBox.ButtonRole.AcceptRole)
            no_auth = None
            if self.settings.authentication_mode not in {"None", "Auto"}:
                no_auth = box.addButton("Retry Without Authentication", QMessageBox.ButtonRole.ActionRole)
            box.addButton("Show Technical Details", QMessageBox.ButtonRole.HelpRole)
            box.addButton(QMessageBox.StandardButton.Cancel); box.setDetailedText(details); box.exec()
            if box.clickedButton() is best:
                self.quality.setCurrentText("Best"); QTimer.singleShot(0, self.analyse)
            elif no_auth is not None and box.clickedButton() is no_auth:
                QTimer.singleShot(0, self._retry_analysis_without_authentication)
            return
        if self.settings.authentication_mode == "None" and any(term in message.lower() for term in ("private", "sign in", "age", "unavailable", "bot")):
            message += "\n\nTry authenticated browser cookies in Settings → Accounts."
        box = QMessageBox(QMessageBox.Icon.Critical, "Unable to analyse", message, parent=self); box.setDetailedText(details); box.exec()

    def _show_analysis_diagnostics(self):
        box = QMessageBox(QMessageBox.Icon.Information, "Analysis diagnostics", self.summary.text(), parent=self)
        box.setDetailedText(self._analysis_error_details); box.exec()

    def _retry_analysis_without_authentication(self):
        previous = self.settings.authentication_mode; self.settings.authentication_mode = "None"
        try: self.analyse()
        finally: self.settings.authentication_mode = previous

    def _select_items(self, selected: bool):
        self.item_table.blockSignals(True)
        for row in range(self.item_table.rowCount()):
            if selected and self.item_table.isRowHidden(row): continue
            self.item_table.item(row, 0).setCheckState(Qt.CheckState.Checked if selected else Qt.CheckState.Unchecked)
        self.item_table.blockSignals(False)
        self._update_selection_count()

    def _invert_items(self):
        self.item_table.blockSignals(True)
        for row in range(self.item_table.rowCount()):
            if self.item_table.isRowHidden(row): continue
            item = self.item_table.item(row, 0); item.setCheckState(Qt.CheckState.Unchecked if item.checkState() == Qt.CheckState.Checked else Qt.CheckState.Checked)
        self.item_table.blockSignals(False)
        self._update_selection_count()

    def _refresh_audio_languages(self, *, preserve_missing=True):
        selected = self.audio_language.currentData()
        formats = [value for item in self.items for value in item.inspection.get("formats", []) if value.get("audio")]
        languages = sorted({language_code(value.get("language")) for value in formats} - {""})
        self.audio_language.clear(); self.audio_language.addItem("Automatic / best available", "")
        if any(value.get("original") for value in formats): self.audio_language.addItem("Original (where explicitly reported)", "@original")
        for code in languages: self.audio_language.addItem(f"{friendly_language(code)} ({code})", code)
        index = self.audio_language.findData(selected)
        if selected and index < 0 and preserve_missing:
            label = "Original" if selected == "@original" else selected
            self.audio_language.addItem(f"Unavailable in inspected metadata — still required: {label}", selected)
            index = self.audio_language.count() - 1
        self.audio_language.setCurrentIndex(max(0, index))
        self.audio_language.setEnabled(self.audio_language.count() > 1)

    def _current_options(self) -> DownloadOptions:
        return DownloadOptions(
            compatibility=self.compatibility.currentText(), quality=self.quality.currentText(), container=self.container.currentText(),
            audio_format=self.audio_format.currentText(), audio_bitrate=self.audio_bitrate.currentText(),
            audio_language=self.audio_language.currentData() or "",
            embed_thumbnail=self.embed_thumb.isChecked(), embed_metadata=self.embed_meta.isChecked(),
            embed_chapters=self.embed_chapters.isChecked(), embed_subtitles=self.embed_subtitles.isChecked(),
            write_subtitles=self.write_subtitles.isChecked(), keep_original=self.keep_original.isChecked(),
            subtitle_language=self.subtitle_language.text().strip(), subtitle_source=self.subtitle_source.currentText(),
            verify_postprocessing=self.verify_postprocessing.isChecked(), filename_template=self.template.currentText(),
            download_dir=self.folder.text().strip(), cookies_browser=self.settings.cookies_browser,
            authentication_mode=self.settings.authentication_mode, browser_profile=self.settings.browser_profile,
            cookies_file=self.settings.cookies_file,
        )

    def enqueue_selected(self):
        if self.analysis_stale: return
        selected = [item for row, item in enumerate(self.items) if self.item_table.item(row, 0).checkState() == Qt.CheckState.Checked]
        if not selected: QMessageBox.information(self, "Queue", "Select at least one item."); return
        self._enqueue_payload(selected, self.torrent_context, self._current_options())

    def _enqueue_payload(self, selected: list[MediaItem], torrent_context: TorrentMetadata | None,
                         options: DownloadOptions):
        if not selected:
            return
        if torrent_context:
            try:
                validate_torrent_connection(self.settings.torrent_connection_mode)
            except ValueError:
                QMessageBox.warning(self, "Torrent connection", TORRENT_TOR_ERROR); return
            indices = [item.playlist_index for item in selected if item.playlist_index]
            item = MediaItem(torrent_context.source, torrent_context.name, source="Torrent",
                             original_url=torrent_context.source, file_size=sum(i.file_size for i in selected))
            torrent_options = DownloadOptions(download_dir=self.settings.torrent_download_dir)
            job = DownloadJob(item=item, options=options, kind="torrent", effective_connection=self.settings.torrent_connection_mode,
                              total_bytes=item.file_size, torrent_source=torrent_context.source,
                              torrent_file_indices=indices, torrent_private=torrent_context.is_private,
                              torrent_file_paths=[str(Path(media.uploader) / media.title) if media.uploader else media.title for media in selected],
                              torrent_trackers=list(torrent_context.trackers))
            job.options = torrent_options
            job.collection_id="import:"+uuid4().hex; job.collection_name=torrent_context.name
            self.database.save_job(job); self._history_refresh_state.invalidate(); self.jobs[job.id] = job
            self._refresh_queue(); self._refresh_history(); self.tabs.setCurrentIndex(1); return
        organised = organised_folder(options.download_dir, selected, self.settings.create_subfolders)
        created_directory = organised if Path(organised) != Path(options.download_dir) and not Path(organised).exists() else ""
        queued = []
        for item,(collection_id,collection_name) in zip(selected,assign_collections(selected)):
            item_options = copy.deepcopy(options)
            for key, value in self._item_overrides.get(id(item), {}).items(): setattr(item_options, key, value)
            item_options.download_dir = organised
            if len(selected) > 1 and "playlist_index" not in item_options.filename_template and item.playlist_index:
                item_options.filename_template = "%(playlist_index)03d - " + item_options.filename_template
            job = DownloadJob(item=item, options=item_options, created_job_directory=created_directory,
                              effective_connection=self.settings.connection_mode, collection_id=collection_id,collection_name=collection_name)
            queued.append(job)
        if any(verified_media_key(job.item.media_identity) for job in queued):
            self._review_archive_batch(queued)
        else:
            self._persist_queued_jobs(queued)

    def _persist_queued_jobs(self, queued: list[DownloadJob]):
        if not queued:
            return
        # The visible queue is published only after the entire admission commits.
        # A failed SQL write/serialization cannot leave phantom runnable entries.
        self.database.save_jobs(queued)
        if queued: self._history_refresh_state.invalidate()
        self.jobs.update((job.id, job) for job in queued)
        self._persist_settings(); self._refresh_queue(); self._refresh_history(); self.tabs.setCurrentIndex(1)

    def _queued_media_identities(self) -> frozenset[str]:
        return frozenset(key for job in self.jobs.values()
                         if (job.id in self.active or job.status in {JobStatus.WAITING, JobStatus.PAUSED})
                         and (key := verified_media_key(job.item.media_identity)))

    def _review_archive_batch(self, queued: list[DownloadJob]):
        if self._archive_review_busy:
            self.statusBar().showMessage("Another download batch is already being checked.", 8000)
            return
        self._archive_review_busy = True
        snapshot = tuple(copy.deepcopy(queued))
        entries = tuple(BatchEntry(verified_media_key(job.item.media_identity) or "") for job in snapshot)
        active = self._queued_media_identities()
        database = self.database
        self.statusBar().showMessage("Checking the selected batch against the download archive…")

        def check(cancel, _progress):
            return snapshot, check_archive_batch(database, entries, active, cancelled=cancel.is_set)

        try:
            self.task_manager.start("archive-review", check, on_result=self._archive_review_ready,
                                    on_error=self._archive_review_error, on_finished=self._archive_review_finished)
        except (OSError, RuntimeError, ValueError):
            self._archive_review_busy = False
            self.statusBar().showMessage("Couldn’t start archive review. Nothing was queued.", 8000)

    def _archive_review_error(self, _message, _details):
        self.statusBar().showMessage("Couldn’t check the download archive. Nothing was queued.", 8000)

    def _archive_review_finished(self, _task_id):
        self._archive_review_busy = False

    def _archive_review_choice(self, summary: str, ready: int, existing: int) -> str:
        if not ready and not existing:
            QMessageBox.information(self, "Download archive review", summary)
            return "cancel"
        box = QMessageBox(self)
        box.setIcon(QMessageBox.Icon.Question)
        box.setWindowTitle("Download archive review")
        box.setText(summary)
        box.setStandardButtons(QMessageBox.StandardButton.Cancel)
        queue = box.addButton("Queue Ready Items", QMessageBox.ButtonRole.AcceptRole) if ready else None
        force = (box.addButton("Force Re-download Verified Copies", QMessageBox.ButtonRole.ActionRole)
                 if existing else None)
        if force is not None:
            box.setInformativeText("Force also queues the ready items, if any. Verified copies are kept; new downloads use separate folders.")
        box.setDefaultButton(queue or box.button(QMessageBox.StandardButton.Cancel))
        box.exec()
        clicked = box.clickedButton()
        if queue is not None and clicked == queue:
            return "queue"
        if force is not None and clicked == force:
            return "force"
        return "cancel"

    def _archive_review_ready(self, result):
        queued, decisions = result
        if self._closing or decisions is None or len(queued) != len(decisions):
            return
        allowed = {Admission.NEW, Admission.MISSING, Admission.IDENTITY_UNKNOWN}
        selected = [job for job, decision in zip(queued, decisions) if decision in allowed]
        force = False
        if any(decision not in {Admission.NEW, Admission.IDENTITY_UNKNOWN} for decision in decisions):
            counts = Counter(decisions)
            summary = (
                f"Ready to queue: {len(selected)}\n"
                f"Verified existing: {counts[Admission.EXISTING]}\n"
                f"Previously downloaded — file missing: {counts[Admission.MISSING]}\n"
                f"Storage unavailable: {counts[Admission.STORAGE_UNAVAILABLE]}\n"
                f"Needs verification: {counts[Admission.NEEDS_VERIFICATION]}\n"
                f"Already queued or repeated: {counts[Admission.ALREADY_QUEUED] + counts[Admission.REPEATED]}"
            )
            choice = self._archive_review_choice(summary, len(selected), counts[Admission.EXISTING])
            if choice == "cancel":
                return
            force = choice == "force"
        if self._closing:
            return
        current = self._queued_media_identities()
        ready = []
        for job, decision in zip(queued, decisions):
            forced = force and decision == Admission.EXISTING
            if (decision not in allowed and not forced) or verified_media_key(job.item.media_identity) in current:
                continue
            if forced or decision == Admission.MISSING:
                # A new, unshared destination prevents replacing a file that
                # reappeared after confirmation. The engine creates it on use.
                target = Path(job.options.download_dir) / f"MediaGrabber-{uuid4()}"
                job.options.download_dir = str(target)
                job.created_job_directory = str(target)
                job.fresh_archive_destination = True
                job.force_archive_redownload = forced
                job.options.protect_distinct_output = True
            ready.append(job)
        try:
            self._persist_queued_jobs(ready)
        except (sqlite3.Error, OSError, TypeError, ValueError):
            self.statusBar().showMessage("Couldn’t save the reviewed batch. Nothing was queued.", 8000)

    def _dispatch(self):
        if self.queue_batch.busy: return
        capacity = DispatchCapacity.from_queue(
            self.jobs, self.active, self.settings.concurrent_downloads, self.settings.torrent_max_active,
        )
        deferred_archive_claims = 0
        for job in capacity.waiting(self.jobs.values()):
            # Stage only scalar dispatch metadata. Do not publish active
            # ownership or mutate the displayed job until SQLite accepts it.
            staged = copy.copy(job)
            lease = None
            if job.kind == "torrent":
                settings = copy.deepcopy(self.settings)
                operation = lambda cancel, progress, j=copy.deepcopy(job), s=settings: _torrent_download_operation(j, s, cancel, progress)
                staged.status = JobStatus.FETCHING_METADATA if job.torrent_source.startswith("magnet:?") else JobStatus.DOWNLOADING
            else:
                key = verified_media_key(job.item.media_identity)
                if key and deferred_archive_claims >= 8:
                    continue
                try: proxy = self._proxy()
                except (ValueError, ConnectionError): continue
                settings = copy.deepcopy(self.settings)
                runtime = self.runtime_manager.snapshot()
                staged.status = JobStatus.ANALYSING; staged.postprocessing_stage = "Resolving media"
                staged.active_extractor_task = True; staged.active_transfer_task = False; staged.active_postprocess_task = False
                staged.last_state_transition = staged.last_progress_timestamp = time.time()
                tor = self.managed_tor if settings.connection_mode == "Managed Tor" else None
                if tor:
                    staged.tor_process_state = "Running" if tor.process and tor.process.poll() is None else "Not running"
                    staged.tor_bootstrap = tor.bootstrap_percent
                    staged.tor_socks_state = "Connected" if tor.proxy_url else "Failed"
                    staged.tor_socks_endpoint = f"127.0.0.1:{tor.port}" if tor.port else ""
                    staged.tor_control_endpoint = f"127.0.0.1:{tor.control_port}" if tor.control_port else ""
                    staged.tor_internet_state = self.tor_internet_state
                    staged.tor_current_exit_ip = tor.current_exit_ip; staged.tor_previous_exit_ip = tor.previous_exit_ip
                    staged.tor_last_circuit_change = tor.last_circuit_change
                if key:
                    operation = lambda cancel, progress, j=copy.deepcopy(staged), p=proxy, s=settings, r=runtime, t=tor, k=key, db=self.database: _reviewed_media_download_operation(db, j, k, p, s, r, cancel, progress, t)
                else:
                    operation = lambda cancel, progress, j=copy.deepcopy(staged), p=proxy, s=settings, r=runtime, t=tor: _media_download_operation(j, p, s, r, cancel, progress, t)
                if key:
                    try:
                        lease = claim_archive_identity(self.database.path, key)
                    except (OSError, ValueError):
                        self.statusBar().showMessage("Couldn’t check download ownership. The item remains queued.", 8000)
                    if lease is None:
                        deferred_archive_claims += 1
                        continue
            try:
                self.database.save_job(staged)
            except (sqlite3.Error, OSError, TypeError, ValueError):
                if lease is not None: lease.close()
                self.statusBar().showMessage("Couldn’t save the download state. The item remains queued.", 8000)
                break
            task_id = f"job-{job.id}"
            before = vars(job).copy()
            vars(job).update(vars(staged))
            self.active[job.id] = task_id
            self._dispatch_attempts[job.id] = uuid4()
            if lease is not None: self._archive_leases[job.id] = lease
            try:
                self.task_manager.start(f"download-{job.kind}", operation, task_id=task_id,
                                        on_result=self._job_result, on_progress=self._job_progress,
                                        on_error=self._job_error, on_finished=self._job_finished)
            except (RuntimeError, OSError, ValueError):
                if task_id in self.task_manager.active_ids():
                    # An existing or uncertain owner must still settle before
                    # any retry is possible.
                    self._history_refresh_state.invalidate()
                    self.statusBar().showMessage("Couldn’t confirm worker startup. The current owner was retained.", 8000)
                    break
                self.active.pop(job.id, None)
                self._dispatch_attempts.pop(job.id, None)
                if lease := self._archive_leases.pop(job.id, None): lease.close()
                vars(job).update(before)
                try:
                    self.database.save_job(job)
                except (sqlite3.Error, OSError, TypeError, ValueError):
                    job.status = JobStatus.INTERRUPTED
                    self.statusBar().showMessage("Worker did not start and queue state couldn’t be restored. Review the interrupted item.", 8000)
                else:
                    self.statusBar().showMessage("Worker did not start. The item remains queued.", 8000)
                self._history_refresh_state.invalidate()
                self._refresh_queue(job_id=job.id)
                self._refresh_history()
                break
            capacity.consume(job.kind)
            self._history_refresh_state.invalidate()
        self._refresh_activity()

    def _watchdog_jobs(self):
        changed = False
        for job in self.jobs.values():
            if reconcile_stuck_job(job):
                changed = True; self.database.save_job(job); self._history_refresh_state.invalidate()
                if job.status == JobStatus.FAILED and job.id in self.active:
                    self.task_manager.cancel(self.active[job.id])
                    self.console_store.append("ERROR", job.error, job.id, "error")
        if changed: self._refresh_queue(); self._refresh_selected_job_details(); self._refresh_history()

    def _job_progress(self, payload: object):
        if isinstance(payload, DownloadJob):
            # The downloader emits one final snapshot before returning.
            # Commit terminal state only through the owned result callback,
            # where a qualifying archive candidate shares the transaction.
            if payload.status not in {JobStatus.COMPLETED, JobStatus.COMPLETED_WARNINGS}:
                self._job_changed(payload)
        elif isinstance(payload, dict) and "console" in payload:
            category, message, level = payload["console"]
            self.console_store.append(category, message, str(payload.get("job_id") or ""), level)

    def _job_result(self, result: DownloadJob | _DownloadResult):
        job, baseline = (result.job, result.baseline) if isinstance(result, _DownloadResult) else (result, None)
        files = result.files if isinstance(result, _DownloadResult) else ()
        attempt = self._dispatch_attempts.get(job.id)
        if attempt is None or job.id not in self.active or job.id not in self.jobs:
            return
        self._job_changed(job, archive_attempt=attempt, archive_baseline=baseline, archive_files=files)

    def _job_changed(self, job: DownloadJob, *, archive_attempt: UUID | None = None,
                     archive_baseline: ArchiveFileBaseline | None = None, archive_files=()):
        current = self.jobs.get(job.id)
        if current and current.collection_id and not job.collection_id:
            job.collection_id=current.collection_id; job.collection_name=current.collection_name
        elif current and current.collection_id==job.collection_id and not job.collection_name:
            job.collection_name=current.collection_name
        if current and current.status == JobStatus.CANCELLED and job.status == JobStatus.PAUSED:
            job.status = JobStatus.CANCELLED
        if job.effective_connection == "Managed Tor" and not job.tor_current_exit_ip:
            job.tor_current_exit_ip = self.managed_tor.current_exit_ip
        if job.status == JobStatus.FAILED and job.failure_code == "HTTP 403" and job.effective_connection == "Managed Tor":
            state, message = classify_tor_target(self.tor_internet_state, job.error)
            if state == "target_rejected":
                job.failure_code = "Target rejected Tor"; job.error = message
        job.updated_at = datetime.now(timezone.utc).isoformat()
        try:
            if (archive_attempt is not None and job.resolved_media_identity == job.item.media_identity
                    and self.database.archive_candidate_eligible(job)):
                if archive_files:
                    self.database.save_archive_completion(job, archive_attempt, files=archive_files)
                elif archive_baseline is None:
                    self.database.save_archive_completion(job, archive_attempt)
                else:
                    self.database.save_archive_completion(job, archive_attempt, baseline=archive_baseline)
            else:
                self.database.save_job(job)
        except (sqlite3.Error, OSError, TypeError, ValueError):
            # Do not present an uncommitted worker result as a durable success.
            # The existing owner still settles via _job_finished; no replay
            # or deletion is triggered here.
            self.statusBar().showMessage("Couldn’t save a worker update. The last saved state was kept.", 8000)
            return
        self.jobs[job.id] = job
        row = history_row(job)
        if self._history_refresh_state.needs_refresh(row): self._history_refresh_state.invalidate()
        self._refresh_queue(job_id=job.id)
        if self._history_refresh_state.needs_refresh(row): self._refresh_history()
        # Only this successfully persisted callback row is acknowledged here;
        # unrelated mutable jobs may not yet match what is in the database/UI.
        if not self._history_refresh_state.pending: self._history_refresh_state.remember(row)
        if job.kind == "torrent":
            marker = (job.status.value, int(job.progress))
            if marker != getattr(self, "_last_aria_console", {}).get(job.id):
                if not hasattr(self, "_last_aria_console"): self._last_aria_console = {}
                self._last_aria_console[job.id] = marker
                self.console_store.append("ARIA2", f"{job.status.value} • {job.progress:.1f}% • {human_bytes(job.speed)}/s", job.id)
        if job.status == JobStatus.FAILED:
            self._show_job_banner(job, f"Download failed: {job.failure_code or job.error}")
            self.console_store.append("ERROR", job.error or job.failure_code, job.id, "error")
        elif job.status == JobStatus.COMPLETED_WARNINGS:
            self._show_job_banner(job, "Completed with warnings — view details")
            for warning in job.warnings: self.console_store.append("WARNING", warning, job.id, "warning")

    def _job_error(self, message: str, details: str):
        from .logging_setup import redact_secrets
        safe = redact_secrets(message); self.statusBar().showMessage(f"Background job failed: {safe}", 8000)
        self.console_store.append("ERROR", safe, level="error")

    def _job_finished(self, task_id: str):
        job_id = task_id.removeprefix("job-")
        self.active.pop(job_id, None)
        self._dispatch_attempts.pop(job_id, None)
        if lease := self._archive_leases.pop(job_id, None): lease.close()
        # The latest removal decision supersedes an older restart request;
        # especially, keep-files removal must never delete restart data first.
        if job_id in self.pending_removals: self.pending_restarts.pop(job_id, None)
        if self.queue_restart.owns(job_id):
            self.queue_restart.owner_stopped(job_id)
            self._refresh_activity()
            return
        if job_id in self.pending_removals:
            delete_files = self.pending_removals.pop(job_id)
            if job_id not in self._delete_slice_ids and not self._removal_allowed(job_id):
                self._removal_eligibility.pop(job_id,None)
                if self.queue_batch.is_waiting(job_id): self.queue_batch.settle(job_id,"Clear scope changed; entry retained")
                self._refresh_queue(); self._refresh_history(); self._refresh_activity(); return
            if self.queue_batch.is_waiting(job_id):
                if job_id in self._delete_slice_ids:
                    self._start_file_slice_if_ready()
                    self._refresh_activity()
                    return
                try:
                    if job := self.jobs.get(job_id): self._remove_job(job, delete_files)
                except Exception as error:
                    detail = str(error) or type(error).__name__
                    if job is not None and interrupt_unowned_job(job):
                        job.technical_details = "Worker stopped; queue removal failed and entry was retained."
                        try: self.database.save_job(job); self._history_refresh_state.invalidate()
                        except Exception: detail += "; stopped-state persistence also failed"
                    self.queue_batch.settle(job_id, detail)
                else: self.queue_batch.settle(job_id)
            elif job := self.jobs.get(job_id): self._remove_job(job, delete_files)
        elif (job := self.jobs.get(job_id)) and interrupt_unowned_job(job):
            # A stopped worker with no committed terminal result must not
            # remain visibly running or be dispatched automatically.
            try:
                self.database.save_job(job)
            except (sqlite3.Error, OSError, TypeError, ValueError):
                self.statusBar().showMessage("Worker stopped, but the interrupted state couldn’t be saved.", 8000)
            self._history_refresh_state.invalidate()
        self._refresh_queue(); self._refresh_history(); self._refresh_activity()

    def _selected_jobs(self) -> list[DownloadJob]:
        ids = []
        for index in self.queue_table.selectionModel().selectedRows():
            value = index.data(JOB_ID_ROLE)
            if value: ids.append(value)
        return [self.jobs[value] for value in ids if value in self.jobs]

    def pause_selected(self): self._pause(self._selected_jobs())
    def pause_all(self): self._pause(list(self.jobs.values()))
    def _pause(self, jobs):
        if self._start_large_queue_action(jobs, "Pause"): return
        saved = False
        for job in jobs:
            if job.status in {JobStatus.COMPLETED,JobStatus.COMPLETED_WARNINGS}: continue
            if job.id in self.active:
                job.status = JobStatus.PAUSED; self.task_manager.cancel(self.active[job.id])
            elif job.status == JobStatus.WAITING: job.status = JobStatus.PAUSED
            self.database.save_job(job); self._history_refresh_state.invalidate(); saved = True
        self._refresh_queue()
        if saved: self._refresh_history()
    def resume_selected(self): self._resume(self._selected_jobs())
    def resume_all(self): self._resume(list(self.jobs.values()))
    def _resume(self, jobs):
        if self._start_large_queue_action(jobs, "Resume"): return
        saved = False
        for job in jobs:
            if job.status in {JobStatus.PAUSED, JobStatus.FAILED, JobStatus.CANCELLED, JobStatus.INTERRUPTED}:
                if job.kind == "media" and job.status == JobStatus.FAILED and (
                        requires_authentication(job.error) or job.failure_code.startswith("auth.")):
                    # An explicit retry after reconnect uses the applied account
                    # choice, preserving all unrelated captured download options.
                    for name in ("authentication_mode", "cookies_browser", "browser_profile", "cookies_file"):
                        setattr(job.options, name, getattr(self.settings, name))
                prepare_resumable_job(job); self.database.save_job(job); self._history_refresh_state.invalidate(); saved = True
        self._refresh_queue()
        if saved: self._refresh_history()
    def cancel_selected(self):
        selected = self._selected_jobs()
        if self._start_large_queue_action(selected, "Cancel"): return
        saved=False
        for job in selected:
            if job.status in {JobStatus.COMPLETED,JobStatus.COMPLETED_WARNINGS,JobStatus.CANCELLED}: continue
            job.status = JobStatus.CANCELLED
            if job.id in self.active: self.task_manager.cancel(self.active[job.id])
            self.database.save_job(job); self._history_refresh_state.invalidate()
            saved=True
        self._refresh_queue()
        if saved: self._refresh_history()
    def retry_selected(self): self._resume(self._selected_jobs())

    def _start_large_queue_action(self, jobs, action):
        if self._queue_action_blocked(): return True
        if len(jobs) <= 32: return False
        settings = copy.deepcopy(self.settings)
        self.queue_batch.start((job.id for job in jobs),
            lambda ids: self._apply_queue_slice(ids, action, settings), action)
        return True

    def _queue_action_blocked(self):
        if self._closing:
            self.statusBar().showMessage("The app is closing; queue actions are unavailable.", 5000)
            return True
        if self.queue_batch.busy:
            self.statusBar().showMessage("A queue batch is running; stop it or wait before another action.", 5000)
            return True
        return False

    def _apply_queue_slice(self, ids, action, settings, eligible=None):
        changed = []; cancel_tasks = []
        for job_id in ids:
            current = self.jobs.get(job_id)
            if current is None: continue
            if eligible is not None and not eligible(current): continue
            if current.status in {JobStatus.COMPLETED,JobStatus.COMPLETED_WARNINGS}: continue
            job = copy.deepcopy(current)
            if action == "Pause":
                if job.id not in self.active and job.status != JobStatus.WAITING: continue
                job.status = JobStatus.PAUSED
            elif action == "Resume":
                if job.status not in {JobStatus.PAUSED, JobStatus.FAILED, JobStatus.CANCELLED, JobStatus.INTERRUPTED}: continue
                if job.kind == "media" and job.status == JobStatus.FAILED and (
                        requires_authentication(job.error) or job.failure_code.startswith("auth.")):
                    for name in ("authentication_mode", "cookies_browser", "browser_profile", "cookies_file"):
                        setattr(job.options, name, getattr(settings, name))
                prepare_resumable_job(job)
            elif action == "Cancel":
                if job.status in {JobStatus.COMPLETED,JobStatus.COMPLETED_WARNINGS,JobStatus.CANCELLED}: continue
                job.status = JobStatus.CANCELLED
            else: raise ValueError("Unsupported queue batch action")
            changed.append(job)
            if action != "Resume" and job.id in self.active: cancel_tasks.append(self.active[job.id])
        self.database.save_jobs(changed)
        if changed: self._history_refresh_state.invalidate()
        self.jobs.update((job.id, job) for job in changed)
        for task in cancel_tasks: self.task_manager.cancel(task)
        return len(ids) - len(changed)

    def _queue_batch_progress(self, info):
        self.stop_queue_batch.setEnabled(self.queue_batch.busy)
        self.queue_more_button.setEnabled(not self.queue_batch.busy and not self._closing)
        self.collections.refresh(info if self.queue_batch.busy else None)
        self.statusBar().showMessage(("Stopped — " if info['cancelled'] else "") + f"{info['label']}: {info['completed']} completed; {info['failed']} failed; "
            f"{info.get('skipped', 0)} unchanged; {info['pending']} pending. " + info['error'])

    def _queue_batch_finished(self, info):
        if self._closing: return
        self._queue_batch_progress(info)
        self._refresh_queue(); self._refresh_history()
    def restart_selected(self):
        if self._queue_action_blocked(): return
        selected = self._selected_jobs()
        if not selected: return
        ids = tuple(job.id for job in selected)
        choice = self._confirm_restart(selected)
        if choice == "cancel" or self._queue_action_blocked(): return
        self.queue_restart.start(ids, choice)

    def _confirm_restart(self, jobs: list[DownloadJob]) -> str:
        active = sum(job.id in self.active for job in jobs)
        completed = sum(job.status in {JobStatus.COMPLETED, JobStatus.COMPLETED_WARNINGS} for job in jobs)
        box = QMessageBox(QMessageBox.Icon.Question, "Restart selected jobs",
            f"Restart {len(jobs):,} selected downloads from the beginning?\n\n{active:,} active; {completed:,} completed.", parent=self)
        box.setTextFormat(Qt.TextFormat.PlainText)
        box.setInformativeText("Keep files leaves previous downloads and partial files untouched.\n"
            "Replace files permanently deletes recorded files created by this app.\n"
            "Running downloads will stop first. Each restart uses a new folder.")
        box.setDetailedText("Keep retains ALL old files, including partial/temporary state. "
            "Every restart uses a fresh subfolder to avoid reusing partial data.\n"
            "Replace permanently deletes only recorded job-owned outputs inside the download folder; "
            "unrecorded files are never deleted.\n"
            "Active tasks must stop before cleanup. Interrupted preparation stays non-runnable until reviewed.\n"
            "Stop finishes the admitted slice (up to 32 jobs), then stops further restarts. "
            "Failed preparation retains its queue entry and diagnostic details.")
        keep = box.addButton("Restart, keep files", QMessageBox.ButtonRole.AcceptRole)
        replace = box.addButton("Restart, replace files", QMessageBox.ButtonRole.DestructiveRole)
        box.addButton(QMessageBox.StandardButton.Cancel)
        box.setDefaultButton(keep); box.setEscapeButton(QMessageBox.StandardButton.Cancel); box.exec()
        return "keep" if box.clickedButton() is keep else "replace" if box.clickedButton() is replace else "cancel"

    def remove_selected(self):
        self._remove_jobs(self._selected_jobs(),self._confirm_remove)

    def _remove_jobs(self, selected, confirm, eligible=None):
        if self._queue_action_blocked(): return
        if not selected: return
        selected_ids = [job.id for job in selected]
        choice = confirm(selected)
        if choice == "cancel" or self._queue_action_blocked(): return
        before=len(selected_ids)
        if eligible is not None:
            selected_ids=[key for key in selected_ids if key in self.jobs and eligible(self.jobs[key])]
        omitted=before-len(selected_ids)
        if not selected_ids:
            self.statusBar().showMessage("Nothing removed; jobs no longer match the confirmed clear scope.",5000); return
        for key in selected_ids:
            if eligible is None: self._removal_eligibility.pop(key,None)
            else: self._removal_eligibility[key]=eligible
        # A confirmed removal supersedes earlier restarts for the entire ID
        # snapshot, including owners that finish before their slice is admitted.
        for job_id in selected_ids: self.pending_restarts.pop(job_id, None)
        delete_files = choice == "delete"
        if eligible is not None or delete_files or len(selected_ids) > 32:
            self.queue_batch.start(selected_ids, lambda ids: self._remove_queue_slice(ids, delete_files),
                ("Remove entries and owned files" if delete_files else "Remove entries (keep files)")+
                (f"; {omitted} no longer match" if omitted else ""), wait_each_slice=delete_files)
            return
        removed = pending = 0
        for job_id in selected_ids:
            # The modal dialog processes worker results; use the current
            # inventory, not a job object replaced while confirmation was open.
            job = self.jobs.get(job_id)
            if job is None: continue
            if job.id in self.active:
                self.pending_removals[job.id] = delete_files; self.task_manager.cancel(self.active[job.id])
                pending += 1
            else:
                self._remove_job(job, delete_files); removed += 1
        self._refresh_queue(); self._refresh_history()
        self.statusBar().showMessage(f"Removed {removed} queue entries; {pending} waiting for active tasks to stop. "
            + ("Files created by this app selected for removal." if delete_files else "Downloaded files kept.")
            + (f" {omitted} no longer matched the clear scope." if omitted else ""), 10000)

    def _confirm_remove(self, jobs: list[DownloadJob]) -> str:
        return self._confirm_clear(jobs,"selected jobs")

    def _confirm_clear(self, jobs, scope) -> str:
        active = sum(job.id in self.active for job in jobs)
        completed = sum(job.status in {JobStatus.COMPLETED, JobStatus.COMPLETED_WARNINGS} for job in jobs)
        box = QMessageBox(QMessageBox.Icon.Question, "Remove selected jobs",
            f"Clear {len(jobs):,} {scope} from the queue?\n\n{active:,} active; {completed:,} completed.", parent=self)
        box.setTextFormat(Qt.TextFormat.PlainText)
        box.setInformativeText("Downloaded files are kept unless you choose Delete files. Running downloads will stop first.\n"
            "Deleting files uses Trash where possible; some files may be permanently deleted.")
        box.setDetailedText("Keep files removes queue/history entries only, never downloaded or partial files.\n"
            "Delete files removes only recorded job-owned paths inside the download folder. "
            "Unrecorded files are never deleted. A fully owned folder or final file is moved to Trash when possible; "
            "other recorded files and failed Trash moves use permanent deletion.\n"
            "Active tasks must stop before entries/files are removed. Each admitted worker slice holds at most 32 jobs; "
            "Stop prevents further slices after admitted work finishes. Entries are retained if cleanup fails. "
            "Current collection membership and status are checked again before scoped removal.")
        keep = box.addButton("Clear, keep files", QMessageBox.ButtonRole.AcceptRole)
        delete = box.addButton("Delete files and entries", QMessageBox.ButtonRole.DestructiveRole)
        box.addButton(QMessageBox.StandardButton.Cancel)
        box.setDefaultButton(keep); box.setEscapeButton(QMessageBox.StandardButton.Cancel); box.exec()
        return "list" if box.clickedButton() is keep else "delete" if box.clickedButton() is delete else "cancel"

    def _remove_job(self, job: DownloadJob, delete_files: bool):
        if delete_files: delete_owned_files(job)
        self.database.remove_job(job.id); self._history_refresh_state.invalidate(); self._forget_removed_job(job.id)
        self._removal_eligibility.pop(job.id,None)

    def _forget_removed_job(self, key):
        # Call only after persistence succeeds; retained/active jobs still need
        # their dedup state. Historical console events have their own bound.
        self.jobs.pop(key, None)
        getattr(self, "_last_aria_console", {}).pop(key, None)

    def _removal_allowed(self, key):
        job=self.jobs.get(key); predicate=self._removal_eligibility.get(key)
        return job is not None and (predicate is None or predicate(job))

    def _remove_queue_slice(self, ids, delete_files=False):
        current = [self.jobs[key] for key in ids if self._removal_allowed(key)]
        for key in ids:
            if not self._removal_allowed(key): self._removal_eligibility.pop(key,None)
        inactive = [job for job in current if job.id not in self.active]
        active = [job for job in current if job.id in self.active]
        if delete_files:
            failed = []
            for job in active:
                if self.task_manager.cancel(self.active[job.id]): self.pending_removals[job.id] = True
                else: failed.append(job.id)
            self._delete_slice_ids = tuple(job.id for job in current if job.id not in failed)
            self._start_file_slice_if_ready()
            return BatchOutcome(failed=len(failed), skipped=len(ids)-len(current), waiting=self._delete_slice_ids,
                error="Could not request active task stop; files and entries retained" if failed else "")
        self.database.remove_jobs(job.id for job in inactive)
        if inactive: self._history_refresh_state.invalidate()
        for job in inactive: self._forget_removed_job(job.id); self._removal_eligibility.pop(job.id,None)
        waiting = []; failed = 0
        for job in active:
            if self.task_manager.cancel(self.active[job.id]):
                self.pending_removals[job.id] = False; waiting.append(job.id)
            else: failed += 1
        return BatchOutcome(completed=len(inactive), failed=failed, skipped=len(ids)-len(current),
            waiting=tuple(waiting), error="Could not request active task stop; entries retained" if failed else "")

    def _start_file_slice_if_ready(self):
        if self._closing or not self._delete_slice_ids or self.file_removal.busy: return
        if any(key in self.active for key in self._delete_slice_ids): return
        retained=[key for key in self._delete_slice_ids if not self._removal_allowed(key)]
        self._delete_slice_ids=tuple(key for key in self._delete_slice_ids if key not in retained)
        for key in retained:
            self.pending_removals.pop(key,None); self._removal_eligibility.pop(key,None)
            self.queue_batch.settle(key,"Clear scope changed; entry retained")
        if not self._delete_slice_ids: return
        values = [self.jobs[key] for key in self._delete_slice_ids if key in self.jobs]
        if values:
            try: self.file_removal.start(values)
            except Exception as error:
                detail = str(error) or type(error).__name__
                results = tuple(FileRemovalResult(key, error=detail) for key in self._delete_slice_ids)
                # Admission can fail inside QueueBatch's apply callback. Settle
                # on the next event turn, after its waiting IDs are registered.
                QTimer.singleShot(0, lambda report=results: self._file_cleanup_finished(report))
        else:
            ids = self._delete_slice_ids; self._delete_slice_ids = ()
            for key in ids: self.queue_batch.settle(key)

    def _file_cleanup_finished(self, results):
        if self._closing: return
        ids = self._delete_slice_ids; self._delete_slice_ids = ()
        errors = {result.job_id: result.error for result in results}
        successful = [key for key in ids if not errors.get(key, "Cleanup result missing")]
        try: self.database.remove_jobs(successful)
        except Exception as error:
            detail = (str(error) or type(error).__name__) + "; files may already have moved; queue entries retained"
            errors.update((key, detail) for key in successful)
        else:
            if successful: self._history_refresh_state.invalidate()
            for key in successful: self._forget_removed_job(key)
        for key in ids:
            self.pending_removals.pop(key, None)
            self._removal_eligibility.pop(key,None)
            detail = errors.get(key, "Cleanup result missing")
            if detail and (job := self.jobs.get(key)) and job.status in {
                    JobStatus.ANALYSING, JobStatus.DOWNLOADING, JobStatus.CONVERTING, JobStatus.FETCHING_METADATA, JobStatus.SEEDING}:
                job.status = JobStatus.INTERRUPTED
                job.active_extractor_task = job.active_transfer_task = job.active_postprocess_task = False
                job.technical_details = "Cleanup did not complete; queue entry retained. Some files may already have moved."
                try: self.database.save_job(job); self._history_refresh_state.invalidate()
                except Exception: detail += "; stopped-state persistence also failed"
            self.queue_batch.settle(key, detail)

    def _selected_or_banner_job(self) -> DownloadJob | None:
        selected = self._selected_jobs()
        if selected: return selected[0]
        if self.selected_job_id in self.jobs: return self.jobs[self.selected_job_id]
        return self.jobs.get(getattr(self, "_banner_job_id", ""))

    def _show_job_banner(self, job: DownloadJob, message: str):
        self.job_account_button.setVisible(job.kind == "media" and (requires_authentication(job.error) or job.failure_code.startswith("auth.")))
        self._banner_job_id = job.id; self.job_banner_text.setText(message); self.job_banner.show()

    def retry_banner_job(self):
        if job := self._selected_or_banner_job(): self._resume([job]); self.job_banner.hide()

    def _job_details_text(self, job: DownloadJob) -> str:
        size = f"{human_bytes(job.downloaded_bytes)} / {human_bytes(job.total_bytes)}"
        subtitles = job.verification.get("subtitles") or job.subtitle_details.get("languages") or []
        warning_text = "\n  - ".join(job.warnings) if job.warnings else "None"
        compatibility = job.compatibility_details
        compatibility_text = (
            f"Compatibility profile: {compatibility.get('profile') or job.options.compatibility}\n"
            f"Final container: {compatibility.get('container') or 'Not verified'}\n"
            f"Video codec: {compatibility.get('video_codec') or 'Not verified'}\n"
            f"Audio codec: {compatibility.get('audio_codec') or 'Not verified'}\n"
            f"Subtitle codec: {compatibility.get('subtitle_codec') or 'Not verified'}\n"
            f"Output compatibility: {'Verified' if compatibility.get('verified') else 'Not verified'}\n")
        tor_text = ""
        if job.effective_connection == "Managed Tor":
            changed = "Yes" if job.tor_circuit_changed else "No" if job.tor_circuit_changed is False else "Unknown"
            tor_text = (f"Tor process: {job.tor_process_state}\nBootstrap: {job.tor_bootstrap}%\n"
                        f"SOCKS: {job.tor_socks_state} — {job.tor_socks_endpoint or 'Unknown'}\n"
                        f"Control: {job.tor_control_endpoint or 'Unknown'}\nTor Internet: {job.tor_internet_state}\n"
                        f"Current exit: {job.tor_current_exit_ip or 'Unknown'}\nPrevious exit: {job.tor_previous_exit_ip or 'Unknown'}\n"
                        f"Circuit changed: {changed}\nCircuit retry: {job.tor_circuit_retry}/{job.tor_circuit_retry_limit}\n"
                        f"Target result: {job.tor_target_result}\nLast circuit change: {job.tor_last_circuit_change or 'Never'}\n")
        return (
            f"Title: {job.item.title}\nSource: {job.item.original_url or job.item.source_url}\n"
            f"Extractor: {job.extractor_key or job.item.source or 'Unknown'}\nStatus: {status_summary(job)}\n"
            f"Failure stage: {job.failure_stage or 'None'}\nMetadata: {'Success' if job.metadata_success else 'Not confirmed'}\n"
            f"Formats: {job.formats_playable} playable / {job.formats_total} total\n"
            f"Authentication: {job.effective_authentication or job.options.authentication_mode}\n"
            f"Connection: {job.effective_connection or 'Unknown'}\nQuality: {job.options.quality}\n"
            f"Container: {job.options.container}\nDestination: {job.output_file or job.options.download_dir}\n"
            f"Current stage: {job.postprocessing_stage or job.status.value}\nProgress: {job.progress:.1f}%\n"
            f"Downloaded: {size}\nSpeed: {human_bytes(job.speed)}/s\nETA: {human_duration(job.eta)}\n"
            f"Embedded subtitles: {', '.join(map(str, subtitles)) if subtitles else 'No'}\n"
            f"Embedded thumbnail: {job.verification.get('thumbnail', 'Not verified')}\n"
            f"{compatibility_text}{tor_text}"
            f"Warnings: {warning_text}\nError: {job.error or 'None'}\nTechnical details: {job.technical_details or 'None'}")

    def _queue_selection_changed(self, *_):
        selected = self._selected_jobs()
        hidden = {key for key in self._queue_selection_ids
            if not self.queue_proxy.mapFromSource(self.queue_model.index_for_id(key)).isValid()}
        self._queue_selection_ids = hidden | {job.id for job in selected}
        if selected: self.selected_job_id = selected[0].id
        else: self.selected_job_id = ""
        self._update_queue_counts(len(selected))
        self._refresh_selected_job_details()

    def _update_queue_counts(self, selected_count=None):
        if selected_count is None: selected_count = len(self._selected_jobs())
        shown = self.queue_proxy.rowCount()
        self.queue_counts.setText(f"{selected_count:,} selected · {shown:,} shown · {len(self.jobs):,} total")
        self.queue_empty.setVisible(shown == 0)
        self.queue_empty.setText("No matching queued jobs. Change or clear the queue filters." if self.jobs else
                                 "No downloads yet. Add a URL on Download to get started.")

    def _restore_queue_selection(self):
        visible = restore_ids(self.queue_table, self.queue_model, self._queue_selection_ids)
        if self.selected_job_id not in visible: self.selected_job_id = visible[0] if visible else ""
        self._update_queue_counts(len(visible))

    def clear_queue_filters(self):
        blockers = [QSignalBlocker(widget) for widget in (self.queue_filter, self.queue_status_filter, self.queue_search,self.collections.selector)]
        self.queue_filter.setCurrentText("All"); self.queue_status_filter.setCurrentText("All"); self.queue_search.clear()
        self.collections.selector.setCurrentIndex(0)
        del blockers
        self._refresh_queue(filters_only=True)

    def select_queue(self, scope: str, status: str = "All"):
        if scope not in {"all", "filtered", "visible", "none", "status"} or status not in STATUS_GROUPS:
            raise ValueError("Invalid queue selection scope")
        if scope == "all": self.clear_queue_filters()
        if scope in {"all", "filtered"}: rows = range(self.queue_proxy.rowCount())
        elif scope == "visible": rows = visible_rows(self.queue_table)
        elif scope == "status":
            from .queue_model import STATUS_ROLE
            rows = [row for row in range(self.queue_proxy.rowCount()) if status_matches(self.queue_proxy.index(row, 0).data(STATUS_ROLE), status)]
        else: rows = []
        # Explicit replacement must clear hidden remembered IDs as well.
        self._queue_selection_ids.clear(); self.selected_job_id = ""
        blocker = QSignalBlocker(self.queue_table.selectionModel())
        try: select_rows(self.queue_table, rows)
        finally: del blocker
        self._queue_selection_changed()

    def _refresh_selected_job_details(self):
        job = self.jobs.get(self.selected_job_id)
        text = self._job_details_text(job) if job else ""
        self.job_details.setPlainText(text)
        if self.details_dialog_text is not None:
            self.details_dialog_text.setPlainText(text)
        if not job and self.details_dialog is not None:
            self.details_dialog.setWindowTitle("Download Details — job removed")

    def view_job_details(self):
        if not (job := self._selected_or_banner_job()): return
        self.selected_job_id = job.id
        if self.details_dialog is None:
            dialog = QDialog(self); dialog.setWindowTitle("Download Details"); dialog.resize(650, 520)
            layout = QVBoxLayout(dialog); self.details_dialog_text = QPlainTextEdit(dialog)
            self.details_dialog_text.setReadOnly(True); layout.addWidget(self.details_dialog_text)
            close = QPushButton("Close", dialog); close.clicked.connect(dialog.hide); layout.addWidget(close)
            self.details_dialog = dialog
        self.details_dialog.setWindowTitle(f"Download Details — {job.item.title}")
        self._refresh_selected_job_details(); self.details_dialog.show(); self.details_dialog.raise_()

    def view_job_warnings(self):
        if not (job := self._selected_or_banner_job()): return
        QMessageBox.information(self, "Job Warnings", self._warning_details_text(job))

    def _warning_details_text(self, job: DownloadJob) -> str:
        lines = []
        if job.verification.get("video"): lines.append("✓ Video downloaded")
        if job.verification.get("audio"): lines.append("✓ Audio downloaded")
        if job.verification.get("video") and job.verification.get("audio"): lines.append("✓ Video/audio merged")
        for subtitle in job.verification.get("subtitles") or []: lines.append(f"✓ Subtitle embedded: {subtitle}")
        if job.verification.get("thumbnail") is True: lines.append("✓ Thumbnail embedded")
        if job.verification.get("metadata"): lines.append("✓ Metadata written")
        compatibility = job.compatibility_details
        if compatibility.get("verified"):
            lines.append(f"✓ {compatibility.get('container', 'MP4')} container")
            lines.append(f"✓ Video: {compatibility.get('video_codec', 'verified')}")
            lines.append(f"✓ Audio: {compatibility.get('audio_codec', 'verified')}")
            if job.verification.get("subtitle_count"):
                lines.append(f"✓ Subtitles: {compatibility.get('subtitle_codec', 'mov_text')}")
            if job.verification.get("thumbnail"):
                lines.append("✓ QuickTime-compatible artwork")
            if job.verification.get("faststart"):
                lines.append("✓ MP4 fast start")
        else:
            lines.extend(f"⚠ {risk}" for risk in compatibility.get("risks") or [])
        lines.extend(f"⚠ {warning}" for warning in job.warnings)
        return "\n".join(lines) or "No warnings were recorded."

    def view_job_console(self):
        if not (job := self._selected_or_banner_job()): return
        self.console_job_filter = job.id; self.console_job_label.setText(f"Job: {job.item.title}")
        self.tabs.setCurrentWidget(self.console_tab); self._refresh_console()

    def clear_console_job_filter(self):
        self.console_job_filter = ""; self.console_job_label.setText("All jobs"); self._refresh_console()

    def copy_job_diagnostics(self):
        if job := self._selected_or_banner_job():
            QApplication.clipboard().setText(diagnostics_text(
                job, yt_dlp_version=self.runtime_manager.snapshot().version))
    def open_selected(self):
        for job in self._selected_jobs():
            target = primary_output(job)
            if target and Path(target).exists(): QDesktopServices.openUrl(QUrl.fromLocalFile(target))
    def reveal_selected(self):
        for job in self._selected_jobs():
            target = primary_output(job)
            if target: subprocess.Popen(["open", "-R", target])
    def copy_magnet(self):
        magnets = [job.torrent_source for job in self._selected_jobs() if job.torrent_source.startswith("magnet:?")]
        if magnets: QApplication.clipboard().setText("\n".join(magnets))
    def stop_seeding(self):
        if self._queue_action_blocked(): return
        saved = False
        for job in self._selected_jobs():
            if job.kind == "torrent" and job.status == JobStatus.SEEDING:
                job.status = JobStatus.COMPLETED
                if job.id in self.active: self.task_manager.cancel(self.active[job.id])
                self.database.save_job(job); self._history_refresh_state.invalidate(); saved = True
        self._refresh_queue()
        if saved: self._refresh_history()
    def clear_completed(self):
        self.clear_queue_status("Completed")

    def _capture_queue_more_actions(self):
        scope = self.collections.scope(); key = scope[0]
        summary = self.collections.model.summary(key); counts = dict(summary.counts)
        # Counts are cached; subtract only the bounded set of actual task owners.
        owned_failed = sum(job.status == JobStatus.FAILED and (not key or collection_key(job) == key)
                           for job_id in self.active if (job := self.jobs.get(job_id)) is not None)
        entries = [
            ("retry_failed", "Retry failed", max(0,counts["Failed"]-owned_failed)),
            ("clear_cancelled", "Clear cancelled", counts["Cancelled"]),
            ("clear_failed", "Clear failed", counts["Failed"]),
            ("clear_collection", "Clear current collection", summary.total if key else 0),
            ("cancel_collection", "Cancel current collection", summary.total if key else 0),
        ]
        self.queue_more_heading.setText("Scope: "+self.collections.scope_label(scope))
        available = not self.queue_batch.busy and not self._closing
        for name, label, count in entries:
            item = self.queue_more_actions[name]; item.setData(scope)
            item.setText(f"{label} ({count:,})…"); item.setEnabled(available and count > 0)
        selected = bool(self.queue_table.selectionModel().selectedRows())
        for name in ("restart_selected","clear_selected"):
            self.queue_more_actions[name].setEnabled(available and selected)

    def retry_failed(self, scope=None):
        if self._queue_action_blocked(): return
        scope = self._collection_scope(scope)
        if scope is None: return
        eligible = lambda job:(not scope[0] or collection_key(job)==scope[0]) and job.status==JobStatus.FAILED and job.id not in self.active
        jobs = [job for job in self.jobs.values() if eligible(job)]
        ids = tuple(job.id for job in jobs)
        if not ids: return
        label = self.collections.scope_label(scope)
        if not self._confirm_collection_action("Retry failed",jobs,label) or self._queue_action_blocked(): return
        settings = copy.deepcopy(self.settings)
        self.queue_batch.start(ids,lambda keys:self._apply_queue_slice(keys,"Resume",settings,eligible),"Retry failed "+label)

    def _collection_scope(self, scope=None, *, require_group=False):
        scope=self.collections.scope() if scope is None else scope
        if not isinstance(scope,(tuple,list)) or len(scope)!=2 or not all(isinstance(value,str) for value in scope):
            raise ValueError("Invalid collection scope")
        if (require_group and not scope[0]) or self.collections.model.row_for_id(scope[0]) is None:
            self.statusBar().showMessage("Choose an available collection first.",5000); return None
        return tuple(scope)

    def _collection_clear_requested(self, status, scope):
        if status=="Collection": self.clear_collection(scope)
        else: self.clear_queue_status(status,scope)

    def clear_queue_status(self, status, scope=None):
        if status not in {"Completed","Cancelled","Failed"}: raise ValueError("Unsupported clear status")
        self._clear_collection_scope(status,scope)

    def clear_collection(self, scope=None): self._clear_collection_scope("All",scope,require_group=True)

    def _clear_collection_scope(self, status, scope, *, require_group=False):
        if self._queue_action_blocked(): return
        scope=self._collection_scope(scope,require_group=require_group)
        if scope is None: return
        eligible=lambda job:(not scope[0] or collection_key(job)==scope[0]) and status_matches(job.status.value,status)
        jobs=[job for job in self.jobs.values() if eligible(job)]
        label=f'{status.lower()+" entries" if status!="All" else "jobs"} in {self.collections.scope_label(scope)}'
        self._remove_jobs(jobs,lambda values:self._confirm_clear(values,label),eligible)

    def act_on_collection(self, action, scope=None):
        if action not in {"Pause","Resume","Cancel"}: raise ValueError("Unsupported collection action")
        if self._queue_action_blocked(): return
        scope=self._collection_scope(scope,require_group=True)
        if scope is None: return
        jobs=[job for job in self.jobs.values() if collection_key(job)==scope[0]]; ids=tuple(job.id for job in jobs)
        if not jobs: return
        label=self.collections.scope_label(scope)
        if not self._confirm_collection_action(action,jobs,label) or self._queue_action_blocked(): return
        settings=copy.deepcopy(self.settings)
        eligible=lambda job:collection_key(job)==scope[0]
        self.queue_batch.start(ids,lambda keys:self._apply_queue_slice(keys,action,settings,eligible),action+" "+label)

    def _confirm_collection_action(self, action, jobs, scope):
        completed=sum(job.status in {JobStatus.COMPLETED,JobStatus.COMPLETED_WARNINGS} for job in jobs)
        active=sum(job.id in self.active for job in jobs)
        box=QMessageBox(QMessageBox.Icon.Question,action+" collection",
            f"{action} {len(jobs):,} jobs in {scope}?\n\n{active:,} active; {completed:,} completed.",parent=self)
        box.setInformativeText("Only matching downloads that can perform this action will change. Completed downloads stay completed.")
        box.setDetailedText("The confirmed job IDs are fixed; changing a filter cannot broaden this operation. "
            "Current status and collection membership are checked again before each change.\n"
            "Work is saved in bounded slices of up to 32 jobs. Stop prevents further slices after admitted work finishes. "
            "Completed jobs are never made runnable. Retry failed excludes jobs with active task owners and uses the existing authentication retry policy. "
            "Resume keeps available partial data; this action does not delete downloaded files.")
        box.setTextFormat(Qt.TextFormat.PlainText); box.setStandardButtons(QMessageBox.StandardButton.Ok|QMessageBox.StandardButton.Cancel)
        box.setDefaultButton(QMessageBox.StandardButton.Cancel); box.setEscapeButton(QMessageBox.StandardButton.Cancel)
        return box.exec()==QMessageBox.StandardButton.Ok

    def convert_selected_for_macos(self):
        job = self._selected_or_banner_job()
        if job and job.output_file: self.open_video_converter(job.output_file, quicktime=True)

    def open_video_converter(self, path: object = "", quicktime: bool = False):
        selected_path = path if isinstance(path, str) else ""
        if not hasattr(self, "converter_dialog"):
            dialog = QDialog(self); dialog.setWindowTitle("Convert Media"); dialog.resize(790, 720)
            layout = QFormLayout(dialog)
            self.converter_input = QLineEdit(); choose_in = QPushButton("Choose…")
            choose_in.clicked.connect(self._choose_converter_input); input_row = QHBoxLayout(); input_row.addWidget(self.converter_input); input_row.addWidget(choose_in)
            self.converter_output = QLineEdit(); choose_out = QPushButton("Save As…")
            choose_out.clicked.connect(self._choose_converter_output); output_row = QHBoxLayout(); output_row.addWidget(self.converter_output); output_row.addWidget(choose_out)
            self.converter_profile = QComboBox(); self.converter_profile.addItems(list(PROFILES))
            self.converter_format = QComboBox(); self.converter_format.addItems(list(CONTAINERS))
            self.converter_video = QComboBox(); self.converter_video.addItems(list(VIDEO_CODECS))
            self.converter_audio = QComboBox(); self.converter_audio.addItems(list(AUDIO_CODECS))
            self.converter_quality = QComboBox(); self.converter_quality.addItems(list(QUALITY_LEVELS))
            self.converter_crf = QSpinBox(); self.converter_crf.setRange(0, 51); self.converter_crf.setValue(22)
            quality_row = QHBoxLayout(); quality_row.addWidget(self.converter_quality); quality_row.addWidget(QLabel("CRF")); quality_row.addWidget(self.converter_crf)
            self.converter_resolution = QComboBox(); self.converter_resolution.addItems(list(RESOLUTIONS))
            self.converter_height = QSpinBox(); self.converter_height.setRange(144, 8640); self.converter_height.setValue(1080); self.converter_height.setSuffix(" px high")
            resolution_row = QHBoxLayout(); resolution_row.addWidget(self.converter_resolution); resolution_row.addWidget(self.converter_height)
            self.converter_upscale = QCheckBox("Allow upscaling")
            self.converter_framerate = QComboBox(); self.converter_framerate.addItems(list(FRAME_RATES))
            self.converter_bitrate = QComboBox(); self.converter_bitrate.addItems(list(AUDIO_BITRATES))
            self.converter_subtitles = QComboBox(); self.converter_subtitles.addItems(list(SUBTITLE_MODES))
            self.converter_metadata = QCheckBox("Preserve metadata"); self.converter_chapters = QCheckBox("Preserve chapters"); self.converter_artwork = QCheckBox("Preserve artwork")
            preservation = QHBoxLayout(); preservation.addWidget(self.converter_metadata); preservation.addWidget(self.converter_chapters); preservation.addWidget(self.converter_artwork)
            self.converter_output_mode = QComboBox(); self.converter_output_mode.addItems(["Create new file", "Replace Original"])
            self.converter_result = QPlainTextEdit(); self.converter_result.setReadOnly(True)
            self.converter_progress = QProgressBar(); self.converter_progress.setRange(0, 100)
            controls = QHBoxLayout(); analyse = QPushButton("Analyse"); self.converter_convert = QPushButton("Convert"); close = QPushButton("Close")
            self.converter_convert.setEnabled(False)
            details_button = QPushButton("View Details"); details_button.clicked.connect(self._converter_view_details)
            console_button = QPushButton("Open Console"); console_button.clicked.connect(lambda: self.tabs.setCurrentWidget(self.console_tab))
            analyse.clicked.connect(self._analyse_converter); self.converter_convert.clicked.connect(self._convert_video); close.clicked.connect(dialog.hide)
            controls.addWidget(analyse); controls.addWidget(self.converter_convert); controls.addWidget(details_button); controls.addWidget(console_button); controls.addStretch(); controls.addWidget(close)
            layout.addRow("Input", input_row); layout.addRow("Output", output_row); layout.addRow("Output mode", self.converter_output_mode); layout.addRow("Profile", self.converter_profile)
            layout.addRow("Output Format", self.converter_format); layout.addRow("Video Codec", self.converter_video); layout.addRow("Audio Codec", self.converter_audio)
            layout.addRow("Video Quality", quality_row); layout.addRow("Resolution", resolution_row); layout.addRow("", self.converter_upscale)
            layout.addRow("Frame Rate", self.converter_framerate); layout.addRow("Audio Bitrate", self.converter_bitrate); layout.addRow("Subtitles", self.converter_subtitles)
            layout.addRow("Preservation", preservation)
            layout.addRow("Analysis", self.converter_result); layout.addRow("Progress", self.converter_progress); layout.addRow(controls)
            self.converter_dialog = dialog
            self._converter_updating = False; self._converter_details = None
            self._converter_last_error_details = ""
            self.converter_input.textChanged.connect(self._converter_input_changed)
            self.converter_profile.currentTextChanged.connect(self._converter_profile_changed)
            for widget in (self.converter_format, self.converter_video, self.converter_audio, self.converter_quality,
                           self.converter_resolution, self.converter_framerate, self.converter_bitrate, self.converter_subtitles):
                widget.currentTextChanged.connect(self._converter_manual_changed)
            for widget in (self.converter_crf, self.converter_height): widget.valueChanged.connect(self._converter_manual_changed)
            for widget in (self.converter_upscale, self.converter_metadata, self.converter_chapters, self.converter_artwork): widget.toggled.connect(self._converter_manual_changed)
            self.converter_output_mode.currentTextChanged.connect(self._converter_manual_changed)
            self._converter_apply_options(ConversionOptions(
                profile=self.settings.converter_profile, container=self.settings.converter_container,
                video_codec=self.settings.converter_video_codec, audio_codec=self.settings.converter_audio_codec,
                subtitle_mode=self.settings.converter_subtitle_mode, quality=self.settings.converter_quality,
                resolution=self.settings.converter_resolution, frame_rate=self.settings.converter_frame_rate,
                audio_bitrate=self.settings.converter_audio_bitrate))
        if quicktime:
            self._converter_apply_options(preset_options("macOS / QuickTime"))
        if selected_path:
            self.converter_input.setText(selected_path)
            self.converter_output.setText(default_conversion_output(selected_path, self.converter_format.currentText()))
        self.converter_dialog.show(); self.converter_dialog.raise_()

    def _converter_options(self) -> ConversionOptions:
        return ConversionOptions(
            profile=self.converter_profile.currentText(), container=self.converter_format.currentText(),
            video_codec=self.converter_video.currentText(), audio_codec=self.converter_audio.currentText(),
            subtitle_mode=self.converter_subtitles.currentText(), quality=self.converter_quality.currentText(),
            custom_crf=self.converter_crf.value(), resolution=self.converter_resolution.currentText(),
            custom_height=self.converter_height.value(), allow_upscaling=self.converter_upscale.isChecked(),
            frame_rate=self.converter_framerate.currentText(), audio_bitrate=self.converter_bitrate.currentText(),
            preserve_metadata=self.converter_metadata.isChecked(), preserve_chapters=self.converter_chapters.isChecked(),
            preserve_artwork=self.converter_artwork.isChecked(), replace_original=self.converter_output_mode.currentText() == "Replace Original")

    def _converter_apply_options(self, options: ConversionOptions):
        self._converter_updating = True
        try:
            for widget, value in ((self.converter_profile, options.profile), (self.converter_format, options.container),
                                  (self.converter_video, options.video_codec), (self.converter_audio, options.audio_codec),
                                  (self.converter_subtitles, options.subtitle_mode), (self.converter_quality, options.quality),
                                  (self.converter_resolution, options.resolution), (self.converter_framerate, options.frame_rate),
                                  (self.converter_bitrate, options.audio_bitrate)): widget.setCurrentText(value)
            self.converter_crf.setValue(options.custom_crf); self.converter_height.setValue(options.custom_height)
            self.converter_upscale.setChecked(options.allow_upscaling); self.converter_metadata.setChecked(options.preserve_metadata)
            self.converter_chapters.setChecked(options.preserve_chapters); self.converter_artwork.setChecked(options.preserve_artwork)
            self.converter_output_mode.setCurrentText("Replace Original" if options.replace_original else "Create new file")
        finally: self._converter_updating = False
        if self.converter_output.text():
            self.converter_output.setText(output_with_container(self.converter_output.text(), options.container))
        self._converter_update_controls()

    def _converter_input_changed(self, *_):
        self._converter_details = None
        if hasattr(self, "converter_convert"): self.converter_convert.setEnabled(False)

    def _converter_profile_changed(self, profile: str):
        if self._converter_updating or profile == "Custom": return
        self._converter_apply_options(preset_options(profile, self._converter_options()))
        self._converter_refresh_plan()

    def _converter_manual_changed(self, *_):
        if self._converter_updating: return
        if self.sender() is not self.converter_profile and self.converter_profile.currentText() != "Custom":
            self._converter_updating = True; self.converter_profile.setCurrentText("Custom"); self._converter_updating = False
        if self.sender() is self.converter_format and self.converter_output.text():
            self.converter_output.setText(output_with_container(self.converter_output.text(), self.converter_format.currentText()))
        self._converter_update_controls(); self._converter_refresh_plan()

    def _converter_update_controls(self):
        custom_quality = self.converter_quality.currentText() == "Custom CRF"
        self.converter_crf.setEnabled(custom_quality)
        self.converter_height.setEnabled(self.converter_resolution.currentText() == "Custom")
        self.converter_bitrate.setEnabled(self.converter_audio.currentText() not in {"Copy", "FLAC"})
        available = detect_ffmpeg_encoders()
        for combo, names in ((self.converter_video, VIDEO_CODECS), (self.converter_audio, AUDIO_CODECS)):
            for index, name in enumerate(names):
                if name not in {"Auto", "Copy"}: combo.model().item(index).setEnabled(available.get(name, False))

    def _converter_refresh_plan(self):
        if not self._converter_details: return
        plan = build_conversion_plan(self._converter_details, self._converter_options(), detect_ffmpeg_encoders())
        self.converter_result.setPlainText(format_analysis(self._converter_details, plan))
        self.converter_convert.setEnabled(plan.valid)

    def _choose_converter_input(self):
        chosen = QFileDialog.getOpenFileName(self, "Choose Media", self.settings.converter_output_dir, "Media files (*.mp4 *.mov *.m4v *.mkv *.webm *.avi);;All files (*)")[0]
        if chosen: self.converter_input.setText(chosen); self.converter_output.setText(default_conversion_output(chosen, self.converter_format.currentText()))

    def _choose_converter_output(self):
        extension = {"MP4": "mp4", "MOV": "mov", "M4V": "m4v", "MKV": "mkv", "WebM": "webm"}[self.converter_format.currentText()]
        chosen = QFileDialog.getSaveFileName(self, "Save Converted Media", self.converter_output.text(), f"{self.converter_format.currentText()} media (*.{extension})")[0]
        if chosen: self.converter_output.setText(output_with_container(chosen, self.converter_format.currentText()))

    def _analyse_converter(self):
        path, options = self.converter_input.text().strip(), self._converter_options()
        if not path: return
        self.converter_progress.setValue(0); self.converter_result.setPlainText("Analysing…")
        self.console_store.append("CONVERT", "Analysing local file")
        self.task_manager.start("local-converter-analysis", lambda _cancel, _progress, p=path, o=options: analyse_local_video(p, o),
                                on_result=self._converter_analysis_ready, on_error=self._converter_error)

    def _converter_analysis_ready(self, result: object):
        if not isinstance(result, dict): return
        self._converter_details = result["details"]; self.converter_result.setPlainText(str(result["analysis_text"]))
        self.converter_convert.setEnabled(bool(result["plan"]["valid"])); self.converter_progress.setValue(10)
        self.console_store.append("PLAN", f"{result['plan']['mode']} — {self.converter_format.currentText()}")

    def _convert_video(self):
        source, output, options = self.converter_input.text().strip(), self.converter_output.text().strip(), self._converter_options()
        if not source or not output: return
        if not self._converter_details:
            self.converter_result.setPlainText("Analyse the input before converting."); self.converter_convert.setEnabled(False); return
        plan = build_conversion_plan(self._converter_details, options, detect_ffmpeg_encoders())
        if not plan.valid:
            self.converter_result.setPlainText(format_analysis(self._converter_details, plan)); self.converter_convert.setEnabled(False); return
        self.settings.converter_profile = options.profile; self.settings.converter_container = options.container
        self.settings.converter_video_codec = options.video_codec; self.settings.converter_audio_codec = options.audio_codec
        self.settings.converter_subtitle_mode = options.subtitle_mode; self.settings.converter_quality = options.quality
        self.settings.converter_resolution = options.resolution; self.settings.converter_frame_rate = options.frame_rate
        self.settings.converter_audio_bitrate = options.audio_bitrate; self.settings.converter_output_dir = str(Path(output).parent)
        self.settings_store.save(self.settings)
        self.console_store.append("FFMPEG", "Starting conversion")
        self.converter_convert.setEnabled(False)
        self.task_manager.start("local-converter", lambda _cancel, report, s=source, o=output, p=options: convert_local_video(s, o, p, report),
                                on_result=self._converter_ready, on_progress=self._converter_progress_ready, on_error=self._converter_error)

    def _converter_progress_ready(self, payload: object):
        if isinstance(payload, dict):
            value = int(payload.get("progress") or 0); self.converter_progress.setValue(value)
            extras = []
            if payload.get("elapsed") is not None: extras.append(f"Elapsed {human_duration(float(payload['elapsed']))}")
            if payload.get("fps"): extras.append(f"{payload['fps']} fps")
            if payload.get("eta") is not None: extras.append(f"ETA {human_duration(float(payload['eta']))}")
            if payload.get("speed"): extras.append(str(payload["speed"]))
            self.converter_progress.setFormat(f"{value}%" + (" • " + " • ".join(extras) if extras else ""))
            self.console_store.append("CONVERT", str(payload.get("stage") or "Converting"))

    def _converter_ready(self, result: object):
        if not isinstance(result, dict): return
        conversions = "; ".join(result.get("conversions") or ["Remuxed"])
        self.converter_result.appendPlainText(f"\nCompleted: {result['output']}\n{conversions}\nFinal size: {human_bytes(result.get('final_size', 0))}\nffprobe verification: Passed")
        self.converter_progress.setValue(100); self.converter_convert.setEnabled(True)
        self.console_store.append("VERIFY", f"{self.converter_format.currentText()} output valid")
        self.console_store.append("COMPLETE", f"Converted media: {result['output']}")

    def _converter_error(self, message: str, _details: str):
        self._converter_last_error_details = _details
        self.converter_result.appendPlainText(f"\nFailed: {message}\nUse View Details or open Console for diagnostics.")
        if hasattr(self, "converter_convert"): self.converter_convert.setEnabled(True)
        self.console_store.append("CONVERT", message, level="error")

    def _converter_view_details(self):
        text = self._converter_last_error_details or self.converter_result.toPlainText() or "No conversion details are available yet."
        box = QMessageBox(QMessageBox.Icon.Information, "Conversion Details", "Converter diagnostics", parent=self)
        box.setDetailedText(text); box.exec()

    def _history_selected_job(self) -> DownloadJob | None:
        rows = self.history_table.selectionModel().selectedRows()
        if not rows: return None
        item = self.history_table.item(rows[0].row(), 0); job_id = item.data(Qt.ItemDataRole.UserRole) if item else ""
        return self.jobs.get(job_id) or next((j for j in self.database.search_history() if j.id == job_id), None)

    def _history_context_menu(self, position):
        job = self._history_selected_job()
        if not job: return
        menu = QMenu(self.history_table)
        def select(): self.selected_job_id = job.id; self.jobs.setdefault(job.id, job)
        menu.addAction("Open File", lambda: QDesktopServices.openUrl(QUrl.fromLocalFile(job.output_file)))
        menu.addAction("Reveal in Finder", lambda: subprocess.Popen(["open", "-R", job.output_file]))
        menu.addAction("View Details", lambda: (select(), self.view_job_details()))
        menu.addAction("View Warnings", lambda: (select(), self.view_job_warnings()))
        menu.addAction("View Console", lambda: (select(), self.view_job_console()))
        menu.addAction("Convert for macOS / QuickTime", lambda: self.open_video_converter(job.output_file, quicktime=True))
        menu.addAction("Convert As…", lambda: self.open_video_converter(job.output_file))
        try: menu.exec(self.history_table.viewport().mapToGlobal(position))
        finally: menu.deleteLater()

    def _refresh_queue(self, *_, job_id=None, filters_only=False):
        if not hasattr(self, "queue_table"): return
        view = self.queue_filter.currentText()
        if job_id is not None and view == self.queue_model.view and self.queue_model.rowCount() == len(self.jobs) and (job := self.jobs.get(job_id)):
            collection_fallback=self.collections.sync(job=job)
            selection = self.queue_table.selectionModel(); blocker = QSignalBlocker(selection)
            try:
                before = self.queue_proxy.mapFromSource(self.queue_model.index_for_id(job_id)).isValid()
                updated = self.queue_model.update_job(job, self.settings.connection_mode)
                after = self.queue_proxy.mapFromSource(self.queue_model.index_for_id(job_id)).isValid()
                if updated and before != after: self._restore_queue_selection()
            finally: del blocker
            if updated:
                if collection_fallback: self._refresh_queue(filters_only=True); return
                self.collections.refresh(self.queue_batch.describe() if self.queue_batch.busy else None)
                self._refresh_selected_job_details(); return
        vertical = self.queue_table.verticalScrollBar().value()
        horizontal = self.queue_table.horizontalScrollBar().value()
        focus = QApplication.focusWidget()
        self._queue_selection_ids.intersection_update(self.jobs)
        if self.selected_job_id not in self.jobs: self.selected_job_id = ""
        if not self._queue_selection_ids and self.selected_job_id:
            self._queue_selection_ids.add(self.selected_job_id)
        selection = self.queue_table.selectionModel(); blocker = QSignalBlocker(selection)
        try:
            structural = False
            if not filters_only or view != self.queue_model.view or self.queue_model.rowCount() != len(self.jobs):
                structural = self.queue_model.sync(self.jobs.values(), view, self.settings.connection_mode)
            if not filters_only or self.collections.model.summary("").total!=len(self.jobs):
                self.collections.sync(jobs=self.jobs.values())
            self.queue_proxy.set_filters({"Media": "media", "Torrents": "torrent", "All": ""}[view],
                                         self.queue_status_filter.currentText(), self.queue_search.text(),self.collections.scope()[0])
            self._restore_queue_selection()
            self.queue_presentation.configure(view)
            self._queue_header_view = view
            self._queue_header_populated = self.queue_proxy.rowCount() > 0
        finally: del blocker
        self.queue_table.verticalScrollBar().setValue(vertical)
        self.queue_table.horizontalScrollBar().setValue(horizontal)
        if focus is not None and structural: focus.setFocus()
        self.collections.refresh(self.queue_batch.describe() if self.queue_batch.busy else None)
        self._refresh_selected_job_details()

    def _refresh_history(self, *_):
        if self._closing or not hasattr(self, "history_table"): return
        self._history_refresh_state.invalidate()
        if self.tabs.currentWidget() is not self.history_page:
            # Do not retain stale cells/snapshots across hidden load/clear cycles.
            # Subsequent invalidations coalesce without querying or scanning jobs.
            self._history_refresh_state.discard()
            if self.history_table.rowCount(): self.history_table.setRowCount(0)
            return
        self._render_pending_history()

    def _render_pending_history(self, *_):
        if (self._closing or self.tabs.currentWidget() is not self.history_page or
                not self._history_refresh_state.pending): return
        rows = self.database.search_history_rows(self.history_search.text(), self.history_filter.currentText())
        self.history_empty.setVisible(not rows)
        self.history_empty.setText("No matching history. Try another search or status filter." if self.history_search.text() or self.history_filter.currentText() != "All" else "No history yet. Completed downloads will appear here.")
        previous = self._history_refresh_state.visible_rows
        same_order = (self.history_table.rowCount() == len(rows) == len(previous) and
                      all(old.job_id == new.job_id for old, new in zip(previous, rows)))
        try:
            if not same_order: self.history_table.setRowCount(len(rows))
            for index, row in enumerate(rows):
                for column, value in enumerate(row.cells):
                    if same_order and previous[index].cells[column] == value: continue
                    item = QTableWidgetItem(value)
                    item.setFlags(item.flags() & ~Qt.ItemFlag.ItemIsEditable)
                    if column == 0: item.setData(Qt.ItemDataRole.UserRole, row.job_id)
                    self.history_table.setItem(index, column, item)
        except Exception:
            # Partial widget writes no longer match the last complete snapshot.
            # Retry must rebuild even if the database reverts to older values.
            self._history_refresh_state.discard()
            raise
        self._history_refresh_state.rendered(rows, self.jobs.keys())

    def choose_folder(self):
        chosen = QFileDialog.getExistingDirectory(self, "Choose download folder", self.folder.text())
        if chosen: self.folder.setText(chosen); self._persist_settings()

    def open_torrent(self):
        chosen = QFileDialog.getOpenFileName(self, "Open Torrent", self.settings.torrent_download_dir, "Torrent files (*.torrent)")[0]
        if chosen:
            self.tabs.setCurrentIndex(0); self.input.setPlainText(chosen); self.analyse()

    def show_preferences(self):
        self.tabs.setCurrentWidget(self.settings_panel)

    def show_youtube_account(self):
        self.show_preferences()
        self.settings_panel.sidebar.setCurrentRow(list(self.settings_panel.pages).index("Accounts"))
        self.settings_panel.connect_youtube.setFocus()

    def _apply_account_choice(self, mode: str) -> AppSettings:
        if mode not in {"YouTube Companion", "None"}: raise ValueError("Unsupported account action")
        updated = copy.deepcopy(self.settings)
        updated.authentication_mode = mode; updated.cookies_file = ""
        # Persist first: failure must not be described as an activated choice.
        self.settings_store.save(updated)
        self.settings = updated
        self._inspection_generation += 1
        return copy.deepcopy(updated)

    def _apply_settings(self, settings: AppSettings, proxy_passwords: object):
        self._inspection_generation += 1
        self.settings = settings
        self.tabs.setCollapsed(settings.sidebar_collapsed)
        self.queue_details_section.setExpanded(settings.queue_details_expanded)
        self.queue_presentation.configure(self.queue_model.view,force=True)
        supplied = proxy_passwords if isinstance(proxy_passwords, dict) else {"legacy": str(proxy_passwords or "")}
        for kind, username in (("http", settings.http_proxy_username), ("socks", settings.socks_proxy_username)):
            password = str(supplied.get(kind) or "")
            account = f"{kind}:{username}" if username else ""
            if password and account:
                save_proxy_password(account, password); self.proxy_passwords[account] = password
        self.managed_tor.browser_path = settings.tor_browser_path
        self.folder.setText(settings.download_dir); self.template.setCurrentText(settings.filename_template)
        self.compatibility.setCurrentText(settings.compatibility); self.quality.setCurrentText(settings.quality); self.container.setCurrentText(settings.container)
        self.audio_format.setCurrentText(settings.audio_format); self.audio_bitrate.setCurrentText(settings.audio_bitrate)
        self.embed_thumb.setChecked(settings.embed_thumbnail); self.embed_meta.setChecked(settings.embed_metadata)
        self.embed_chapters.setChecked(settings.embed_chapters); self.embed_subtitles.setChecked(settings.embed_subtitles)
        self.write_subtitles.setChecked(settings.write_subtitles); self.keep_original.setChecked(settings.keep_original)
        self.subtitle_language.setText(settings.subtitle_languages); self.subtitle_source.setCurrentText(settings.subtitle_source)
        self.verify_postprocessing.setChecked(settings.verify_postprocessing)
        self.connection_selector.blockSignals(True); self.connection_selector.setCurrentText(settings.connection_mode); self.connection_selector.blockSignals(False)
        self.settings_store.save(settings); self._apply_theme(); self._update_provider_status()
        if settings.yt_dlp_check_updates_on_startup:
            if not self.startup_timer.isActive(): self.startup_timer.start(250)
        else:
            self.startup_timer.stop()
        self._refresh_connection_status()
        if settings.connection_mode == "Managed Tor" and settings.managed_tor_auto_start and self.managed_tor.state == "Stopped":
            self.managed_tor.start()

    def _update_provider_status(self):
        base_url, server_home = self.settings.provider_base_url, self.settings.provider_server_home
        self.task_manager.start("provider-check", lambda _cancel, _progress, u=base_url, h=server_home: check_provider(u, h),
                                on_result=self._provider_status_ready)

    def _provider_status_ready(self, result):
        tone = {"available": "success", "not_running": "warning", "error": "error"}.get(result.state, "neutral")
        self.provider_label.setText(f"● PO provider: {result.mode or result.state}"); self.provider_label.set_tone(tone); self.provider_label.setToolTip(result.detail)
        if hasattr(self, "runtime_label"):
            self.runtime_label.setText(f"● yt-dlp {self.runtime_manager.snapshot().version}")
        self.console_store.append("APP", f"PO-token provider: {result.mode or result.state} — {result.detail}",
                                  level="info" if result.state == "available" else "warning")

    def _start_yt_dlp_update_check(self):
        if not self.settings.yt_dlp_check_updates_on_startup:
            self.startup_timer.stop()
            return
        self.startup_timer.start(3_600_000)
        auto_install = self.settings.yt_dlp_auto_install_updates
        manager = self.runtime_manager
        self.task_manager.start("yt-runtime", lambda _cancel, _progress, m=manager: m.check_and_update(auto_install, automatic=True),
                                on_result=self._yt_update_ready)
        self.settings_panel._refresh_components(check=True, automatic=True)

    def _yt_update_ready(self, _result: object):
        self._update_provider_status()
        self.settings_panel._refresh_runtime_status()
        self.runtime_label.setText(f"● yt-dlp {self.runtime_manager.snapshot().version}")
        self.console_store.append("APP", f"yt-dlp runtime ready: {self.runtime_manager.snapshot().version}")

    def _persist_settings(self):
        self.settings.download_dir = self.folder.text().strip(); self.settings.compatibility = self.compatibility.currentText(); self.settings.quality = self.quality.currentText(); self.settings.container = self.container.currentText(); self.settings.audio_format = self.audio_format.currentText(); self.settings.audio_bitrate = self.audio_bitrate.currentText(); self.settings.filename_template = self.template.currentText()
        self.settings.embed_thumbnail = self.embed_thumb.isChecked(); self.settings.embed_metadata = self.embed_meta.isChecked(); self.settings.embed_chapters = self.embed_chapters.isChecked(); self.settings.embed_subtitles = self.embed_subtitles.isChecked(); self.settings.write_subtitles = self.write_subtitles.isChecked(); self.settings.keep_original = self.keep_original.isChecked(); self.settings.subtitle_languages = self.subtitle_language.text().strip(); self.settings.subtitle_source = self.subtitle_source.currentText(); self.settings.verify_postprocessing = self.verify_postprocessing.isChecked()
        self.settings.playlist_panel_sizes = (self.playlist_splitter.sizes() if self.preview_section.toggle.isChecked()
                                               else list(self._expanded_preview_sizes))
        self.settings.playlist_options_expanded = self.options_section.toggle.isChecked()
        self.settings.playlist_preview_expanded = self.preview_section.toggle.isChecked()
        geometry = self.normalGeometry() if self.isFullScreen() or self.isMaximized() else self.geometry()
        if self.settings.remember_window_size:
            self.settings.window_width = geometry.width(); self.settings.window_height = geometry.height()
        if self.settings.remember_window_position:
            self.settings.window_x = geometry.x(); self.settings.window_y = geometry.y()
        self.settings_store.save(self.settings)

    def _apply_theme(self):
        apply_theme(QApplication.instance(), self.settings.theme)

    def _system_appearance_changed(self, *_):
        if self.isVisible() and self.settings.theme == "System": self._apply_theme()

    def _initial_checks(self):
        if self.settings.show_first_run_diagnostics and not self.settings.first_run_complete:
            self._start_diagnostics(True)

    def show_component_status(self):
        self._start_diagnostics(False)

    def _start_diagnostics(self, first_run: bool):
        settings, manager = copy.deepcopy(self.settings), self.runtime_manager
        self.task_manager.start("diagnostics", lambda _cancel, _progress, s=settings, m=manager: run_checks(s, m),
                                on_result=self._first_run_diagnostics_ready if first_run else self._diagnostics_ready)

    def _diagnostics_ready(self, results):
        SetupDialog(self.settings, self, self.runtime_manager, results).exec()

    def _first_run_diagnostics_ready(self, results):
        self._diagnostics_ready(results)
        self.settings.first_run_complete = True; self.settings_store.save(self.settings)

    def closeEvent(self, event):
        if not self._closing:
            self._closing = True
            if self.media_details_dialog is not None: self.media_details_dialog.close()
            self._shutdown_persistence_failed = False
            self.file_removal.close()
            self.queue_batch.cancel(abandon=True)
            uncertain = self.queue_restart.close()
            removal_uncertain = [self.jobs[key] for key in self._delete_slice_ids if key in self.jobs]
            for job in removal_uncertain:
                job.technical_details = "Cleanup interrupted during shutdown; queue entry retained; files may already have moved. Review owned files before retrying."
            uncertain.extend(removal_uncertain)
            if uncertain:
                try: self.database.save_jobs(uncertain)
                except Exception:
                    # Persistence cannot prevent owned workers from stopping.
                    # Keep the existing running marker for next-start recovery.
                    self._shutdown_persistence_failed = True
                    self.console_store.append("ERROR", "Cleanup interruption could not be persisted; queue entries retained. Review owned files after restarting.", level="error")
            try: self._persist_settings()
            except Exception:
                self._shutdown_persistence_failed = True
                self.console_store.append("ERROR", "Settings could not be saved during shutdown; review settings after restarting.", level="error")
            for timer in self.findChildren(QTimer):
                timer.stop()
            for job_id in list(self.active):
                job = self.jobs.get(job_id)
                if job:
                    job.status = JobStatus.INTERRUPTED
                    try: self.database.save_job(job)
                    except Exception:
                        self._shutdown_persistence_failed = True
                        self.console_store.append("ERROR", "Interrupted owner state could not be persisted; review queue after restarting.", level="error")
            if self.settings.managed_tor_stop_on_exit:
                self.managed_tor.stop()
        if not self.task_manager.shutdown(10_000):
            event.ignore()
            self.statusBar().showMessage("Waiting for background tasks to stop safely…")
            if not hasattr(self, "shutdown_retry_timer"):
                self.shutdown_retry_timer = QTimer(self); self.shutdown_retry_timer.setSingleShot(True); self.shutdown_retry_timer.timeout.connect(self.close)
            self.shutdown_retry_timer.start(250)
            return
        for lease in self._archive_leases.values(): lease.close()
        self._archive_leases.clear()
        self.database.close()
        if not getattr(self, "_shutdown_persistence_failed", False):
            try: self.clean_marker.unlink(missing_ok=True)
            except OSError: pass
        event.accept()

    def changeEvent(self, event):
        super().changeEvent(event)
        if event.type() == QEvent.Type.WindowStateChange and hasattr(self, "fullscreen_action"):
            self.fullscreen_action.setChecked(self.isFullScreen())
