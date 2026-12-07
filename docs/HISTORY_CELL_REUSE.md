# Visible History cell reuse

Qualified development checkpoint, 2026-12-07, source `96a9180`; hosted run
47795430893 attempt2 passed. This is not a History model/view migration or full
P0 acceptance.

## Confirmed work and regression

`MainWindow._render_pending_history` previously recreated every cell whenever
one history-visible field changed. A 5,000-row History therefore replaced35,000
QTableWidgetItems for a single status update, including unrelated rows.

Three new regression cases failed before the fix (two/800 rows and explicit
unchanged refresh); two filter/failure safeguards already passed. The fix stores
immutable visible HistoryRow snapshots in HistoryRefreshState. When row IDs,
order and table length match, only changed cells are replaced. Structural/filter
identity changes still rebuild, and query/filter/order semantics are unchanged.

Partial rendering errors discard snapshots before propagating the error, so a
retry cannot trust partially changed widgets, including when the DB reverts to
older values. Hidden invalidation releases the visible snapshot tuple together
with existing cached rows. No mutable jobs or Qt cell objects enter this cache.

An existing failure-injection test had expected an unchanged refresh to call
setItem. It now persists a real title change first, injects the same error, and
requires the changed title after successful retry. No failure assertion was
removed. Coverage includes equal-count filter identity swaps, selection and cell
ownership preservation, persistence, partial failure/reversion and hidden release.

Independent review identified an important stale-widget risk: History previously
allowed editing despite having no save-edit path. A direct delegate-editor test
reproduced it (an F2-only probe did not exercise native macOS editing). History
now disables edit triggers and removes ItemIsEditable from its cells. The real
editor regression passes; reviewer found no remaining blocker. Programmatic
external mutation of private table items is not a supported application action.

Focused checks passed55tests offscreen5.33s and native Cocoa9.08s. The approved
final full suite passed1,140tests in180.57s with five existing deprecation warnings
and no skips; JS10/protocol9/pipcheck also passed. The first sandboxed full run
had1,118passes/21failures: existing process
measurement was denied and a unique synthetic Keychain write failed. It is not
a passing suite. The separately approved unsandboxed final run retained every test.
Exact-source hosted qualification passed: Linux1,140tests/6warnings/212.94s,
JS10/no skips; native Cocoa268tests/5warnings/147.46s; backend60/2.15s;
Swift build and25tests/3.019s including both actual-worker tests; protocol9match.
Hosted Qt was6.12.1, not the local6.11.2. Attempt1's package job never acquired
a runner and was cancelled with GitHub internal-server/runner-acquisition errors.
Retrying only unsuccessful jobs produced a passing package job on attempt2,
without source, test or runner changes. Successful source results were retained.
All four actual frozen two-cycle reports passed the shipped strict validator;
startup, dependency/protocol/media checks, signatures, replacement/backup and
archive/extracted launch passed. No release or user installation occurred.

## Paired native observation

One guarded, stopped-timer Cocoa window with5,000 synthetic records, three saved
status transitions and no cProfile, network, credentials or transfer:

| Measure | Before | After |
| --- | --- | --- |
| Cell replacements per callback | 35,000 | 1 |
| Median callback wall time | 271.67ms | 210.37ms |
| Database queries | 3 | 3 |
| Selected identity | Preserved | Preserved |

Query time remained approximately195–203ms before and197–200ms after. This fixes
avoidable allocation, not the remaining full history query/JSON decoding cost.
Do not call the entire History refresh constant-time or the original freeze fixed.
Measurements include production callback persistence and render work; setup,
verification and processEvents repaint are outside the timed callback.

Ignored evidence: `collection_profile_probe.py` history mode and
`history-incremental-{before,after}.json` under the UI-correctness diagnostic folder.
No final installation or new visual layout was exercised.

## Remaining read-path attribution

An isolated synthetic SQLite probe measured fetch, JSON decoding, DownloadJob
reconstruction and HistoryRow projection separately at100/800/1,000/5,000 records,
three samples each. Projected values/order matched the saved fixtures. At5,000,
SQL fetch took6.62–12.52ms, JSON76.56–119.11ms, full object reconstruction
125.27–127.60ms and display projection4.77–5.44ms. A separate cProfile run of the
actual `Database.search_history` corroborated the reconstruction cost. The timed
samples did not use cProfile; there was no GUI, production DB, network or account
access. Evidence: ignored `history-query-profile.json` and its probe script.

A lighter persisted History read path was the next candidate at B7; the local
B8 implementation is documented below. Preserve SQL LIKE/status filtering, indexed-created_at ordering
versus payload display values, backward-compatible defaults/error handling and
explicit-refresh database authority. Do not substitute unsaved mutable jobs.

## Collection diagnostic attribution

A separate cProfile run retained the actual queue diagnostic's assertions and
independent90-second budgets, profiling only its additional collection stage.
At5,000 items, that stage took17.20s with profiler overhead. Its ten
`verified_reload` calls accounted for10.46s cumulative time; these include
independent DB reads, object reconstruction and full-record comparisons.
`_enqueue_payload` took.96s;16`_refresh_queue` calls together took.85s.
These cumulative figures overlap with child calls and must not be added together.

The profiled max heartbeat gap was2.83s;800 items yielded.48s. They are not
unprofiled app-only latency, and cannot be directly compared to hosted runs.
No assertions or budgets were relaxed. RSS/native-thread subprocess measurements
were explicitly omitted in this attribution probe, so it is not a replacement
for the shipped strict frozen report. Guards recorded zero attempted external
operations and zero Qt callback errors; owned workers drained and rows cleared.

The hosted collection metric must continue to be described as whole-diagnostic
latency. Real application admission, visible History, longer-lived progress and
the original800-video freeze remain separate investigation/acceptance work.

## B8 follow-up: display-only read path (local, hosted QA pending)

`Database.search_history_rows` now returns immutable HistoryRows from the same
locked SQL query and Python JSON decoder used by the unchanged full-job API.
`history_row_from_record` projects complete string-valued display fields directly;
legacy/nonstandard records use `DownloadJob.from_dict`, preserving its defaults
and errors. Shared formatting prevents the callback and DB paths from diverging.
No schema migration, new persistent cache, SQLite extension or auth/queue-recovery
change. Explicit refresh still reads the database, including external commits.

A throwaway SQLite JSON projection was rejected despite favorable speed: SQLite
chooses the first duplicate object key while Python chooses the last. Retaining
Python JSON decoding preserves existing saved-record interpretation. No prototype
SQL projection was shipped. JSON decode and full result-list traversal remain O(N).

Nineteen new cases failed before implementation, including the real800-row UI
constructing800full jobs. New tests cover values/defaults, original LIKE columns
and wildcards, status, indexed sort versus payload display date, duplicate keys,
malformed records, external commits and transaction rollback. Existing History
query spies/fault injection now target the display API without weakening assertions.
Independent review found no blocking issue; its missing fast-path invalid-status
case was added and proved RED by removing only the status guard, then restored.
The UI regression now counts all three real model constructors, not just from_dict.
Final focused82passed6.46s and native Cocoa82passed7.68s; JS10/protocol9/pipcheck
passed. Full isolated suite1,160passed155.27s/five existing deprecation warnings,
no skips. Exact-source hosted qualification remains pending.

Paired guarded native5,000-row/three-status-update observation, isolated from test
processes: full-record adapter median221.74ms callback/217.59ms read; projected
reader median52.51ms callback/49.37ms read. The adapter invokes the unchanged real
full-job API and shared formatter; this compares the read paths in the same UI,
not two whole application revisions. Both made3fresh SQL reads and1cell write per
callback, preserved selected identity, and recorded0external-I/O attempts/errors.
Timers were stopped; setup, verification and processEvents repaint were excluded.
Ignored `history-read-path-{before,after}.json` records all samples. An earlier
baseline probe overlapped the tail of an offscreen test run and is not the paired
measurement. These results do not establish whole-app or live-playlist acceptance.
