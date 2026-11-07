# Incremental console filtering

Mission B6 / Q11,A01. This removes measured per-message history work, not all
progress backpressure or the original reported Watch Later freeze.

## Confirmed cost and correction

`MainWindow._console_event_added` asked `ConsoleStore.events` for a filtered copy
of the whole retained buffer, then searched that list for every new event. The
buffer is bounded at10,000 events, but delivery cost grew with its occupancy,
including while Console was hidden. Actual download hooks emit console events
in addition to copied job snapshots, so this is in the download presentation path.

`console_event_matches` now applies identical category/job/level rules to either
one live event or an explicit retained snapshot. Live GUI-thread delivery only
checks its signaled event; filter changes still rebuild the selected history.
Case folding, Subtitles alias, unknown-category fallback, exact job IDs, warning/
error levels and no-whitespace-trimming semantics are preserved. Redaction,
insertion-before-signal ordering, historical events, Clear and autoscroll remain.
This relies on the existing synchronous GUI-thread append/signal contract; it
does not make arbitrary background appends thread-safe or accept a new API for
replaying stale/unstored events.

## Controlled paired observations

Same offscreen real MainWindow fixture, empty task manager, hidden Console,
temporary app data,100 synthetic appends per size, no concurrent benchmark.
Prepopulation signals are blocked only for setup, followed by a real full render.
Every measured append goes through actual ConsoleStore signal and UI delivery.

| Retained before burst | Full delivery scans before → after | Entries inspected before → after | Median event ms before → after |100-event burst ms before → after |
| ---: | ---: | ---: | ---: | ---: |
|100|100 →0|15,050 →0|0.205 →0.165|26.76 →18.02|
|1,000|100 →0|105,050 →0|0.308 →0.166|37.00 →18.33|
|10,000|100 →0|1,000,000 →0|1.522 →0.218|169.23 →23.61|

Final displayed text matched the retained snapshot in both probes; no owned
workers. These are same-fixture observations, not timings used as test thresholds,
real network rates, long-run RSS measurements or total application throughput.
Ignored `console_delivery_probe.py` and `console-delivery-{before,after}.json`
retain evidence under `.superpowers/sdd/2026-11-02-ui-correctness/`.

## Regression evidence and remaining work

Thirteen actual UI regressions RED;37 filter tests already passed (3.08s total).
After correction65 related tests passed4.56s; native Cocoa65passed5.37s.
Independent review50passed3.38s/no blocker. Cases cover hidden/visible pages,
category/job filtering, redaction, zero full-history scans per delivery, explicit
refresh, Clear,10,000-entry bounds and autoscroll. Full isolated suite:
1,133passed156.73s/five existing deprecation warnings/no skips. Exact-source
hosted qualification pending; native CI includes both console test files.

QPlainTextEdit remains bounded by blocks while ConsoleStore is bounded by events;
multiline/filtered live-view retention semantics are unchanged. Explicit filter
refresh is still a full scan. Job snapshot copying, SQLite persistence frequency,
signal backlog, phase/final/cancellation ordering and broader progress coalescing
need separate measurements; no downloader/task protocol was changed here.
