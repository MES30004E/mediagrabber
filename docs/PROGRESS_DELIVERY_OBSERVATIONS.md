# Real-hook progress observations (synthetic only)

Measured November 7, 2026 after the console fixes in4dd309b. This is an
investigation record, not a proposed or implemented coalescing policy.

The diagnostic uses the actual `download_job` hooks, `_media_download_operation`,
TaskManager queued signals and MainWindow persistence/presentation. Only YDL and
external discovery are synthetic. Real temporary SQLite and a tiny nonplayable
owned output are used; process/network/Keychain operations are guarded. The
producer invokes transfer, finished and postprocessor hooks and returns a final
result. Setup, prepopulation, independent verification and shutdown are outside
timed work. Paused background records are fingerprinted across every DB column.

## Findings

- Forty callbacks paced5ms apart produced46 job progress events,45 console events,
  47 full-job copies (including the initial owned copy),47 GUI job callbacks and
  47 SQLite commits. The final progress snapshot and returned result are both
  delivered, explaining the extra terminal persistence. Peak pending events5.
- Two hundred burst callbacks produced206 job/205 console events,207 snapshots,
  callbacks and commits. All events drained; result preceded thread completion.
- One-job,800-job and5,000-job queues were exercised with empty and10,000-event
  console buffers. Larger runs explicitly selected/scrolled to the active UUID;
  all799/4,999 inactive records remained unchanged. Small-fixture burst peak
  pending8; selected800 peaks44/20; selected5000 peaks12/14. These scheduling
  observations are not guaranteed bounds or comparable live-site throughput.
- In these runs delivery remained responsive and did not reproduce the reported
  freeze. Every case had zero pending events, active owners and blocked external
  attempts at completion. This does not prove a bound under stalled-GUI,
  long-running, multiple-worker, network/retry or larger metadata workloads.

The ignored script and `download-progress-*.json` live under
`.superpowers/sdd/2026-11-02-ui-correctness/`. A preliminary800 run selected row0
without verifying its identity; use the later `selected-800` evidence instead.
The first probe also exposed a fixture-only `/var` versus `/private/var` path
comparison; canonicalizing the temporary root preserved the ownership assertion.

## Interpretation and next checks

No progress coalescing was introduced from these small positive results. A
future policy must be measured under bounded stall/long-lived/multiworker loads
and preserve attempt identity, cancellation, phase resets, retries, warnings,
owned paths, terminal result/error and stopped-owner ordering. Console records,
analysis messages and download counters are not interchangeable payloads.

Heartbeat reports contain both periodic gaps and a final tail gap; include both
when reporting maximum GUI delay. In the5,000-job cases, the final full queue
refresh is slower than individual job callbacks. Do not quote only the periodic
heartbeat maximum or attribute synthetic verification costs to application work.
Actual site callback rates and the original800-video freeze remain unmeasured.

## Separate eight-cycle ownership check

One long-lived stopped-timer window completed8×800 analysed-item/admission/
bounded keep-files-removal cycles, then cleared the analysed workspace through
the real empty-result path. Helper scopes released diagnostic locals before
deferred deletion/GC. All6,400 job and6,400 item weakrefs were dead at their
post-clear samples. Window QObject descendants stayed1,299 at baseline and
every sample; task records/threads/owners, queue rows, SQL rows, batch callbacks
and pending IDs returned to zero. No external/worker/deletion attempt or Qt
callback error occurred. RSS was deliberately not collected.

Evidence: ignored `queue_ownership_probe.py` and `queue-ownership-eight-cycles.json`.
This tests those ownership paths over eight synthetic cycles, not real transfers,
all application features, allocator/RSS behavior or days-long operation. It does
not replace the independent frozen lifecycle matrix or user acceptance.
