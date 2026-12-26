# Durable development handover

## Active native branch — 25 December 2026

- Product target: native SwiftUI MediaGrabber. Keep the validated Python
  application as the fallback. The older handover below is historical.
- Published development HEAD: `fb39a3eccf4d2408c1e9ec807aa05f9b212a096c`
  on `codex/native-mediagrabber`. Registration, capture and Disconnect are
  in [hosted run 51816605553](https://github.com/MES30004E/mediagrabber/actions/runs/51816605553).
  All three jobs passed: Linux 1,398 Python and 10 Companion tests; hosted
  Swift build and 146 XCTest cases; both native preview and frozen fallback
  packaging. The signed native check exercised the relocated Companion
  registration and capture lifecycle in a disposable home and ran the
  mounted Download-to-History smoke. It did not sign in to Chrome, save
  or delete real Keychain data, or qualify a release.
- Last all-jobs development checkpoint: `9e2bebbd48482ccf6bf528b11edd2d96abf31a9f`.
  Check
  [run 51813275715](https://github.com/MES30004E/mediagrabber/actions/runs/51813275715)
  for the Download page and Companion package follow-ups. All three jobs
  passed: Linux 1,388 Python tests and 10 Companion tests; Apple Silicon
  146 Swift tests and 141 backend Python tests; frozen fallback packaging.
  The signed native preview passed Node/solver and Companion framing checks,
  completed the mounted loopback transfer, verified playback and Library
  import, showed the completed History row and populated 200-of-240 Download
  page, and passed automated verification of its 24 own-window captures.
  This is a development checkpoint, not live authentication, human visual
  approval, notarization or release qualification.
- Previous `9d3566fb12fbebeb8003545d2d93faee0ae34b68`:
  [run 51768317010](https://github.com/MES30004E/mediagrabber/actions/runs/51768317010)
  for the Swift and signed native package results on the same runner.
  Linux passed 1,363 Python tests and 10 Companion tests; frozen fallback
  packaging passed. Apple Silicon passed the source build and all 145 Swift
  tests. The relocated signed native worker passed the Node/solver probe,
  and the mounted Download workspace completed the loopback transfer,
  playable-output check, journal lookup, and Library import. The signed
  window smoke then failed after writing all 24 capture files: its populated
  Download marker depended on `onAppear` of a table already mounted for the
  one-row review. This did not qualify the full package or verify the PNGs.
- The follow-up keys the Download table probe to the current review and
  waits for mounted 200-of-240 page evidence before capture. The external
  gate rejects missing, duplicate or wrong counts and still requires the
  completed History row. A 132-test focused package/worker suite passed;
  full local suite: 1,367 passed and the same 21 permission failures,
  with no skips. The mounted and restored-window gate passed in run 51813275715.
- Previous `538478c81643554ecb8797026be137d44cb946ed`:
  [run 51765855649](https://github.com/MES30004E/mediagrabber/actions/runs/51765855649)
  for exact-source and signed-package results before claiming qualification.
  Its Apple Silicon source job passed the Swift build, 145 Swift tests,
  300 Python backend tests and the source-window smoke. The latter did not
  exercise the signed package's mounted Download-to-History transfer.
  GitHub cancelled the signed-package job without assigning a runner and
  reported that it was not acquired after multiple attempts.
- Previous `ae740df` [validation run 51622452867](https://github.com/MES30004E/mediagrabber/actions/runs/51622452867)
  queued Apple Silicon source and signed-package jobs independently. Both
  ended without acquiring a runner; Linux passed 1,352 Python tests and
  all 10 Companion tests. Neither native job ran.
- Previous `60013bf` [run 51619841039](https://github.com/MES30004E/mediagrabber/actions/runs/51619841039)
  passed 1,352 Linux Python tests and 10 Companion tests. Apple Silicon
  never acquired a runner, so Swift did not execute and the dependent
  package job was skipped. No Swift assertion failed in that run.
- Previous commit `424d7ef`: the mixed-history regression passed on
  [Intel macOS](https://github.com/MES30004E/mediagrabber/actions/runs/51362683042).
  [Run 51617247873](https://github.com/MES30004E/mediagrabber/actions/runs/51617247873)
  passed 1,351 Linux Python tests and 10 Companion tests. GitHub never
  assigned an Apple Silicon runner, so the Swift and package checks did not
  execute. This is not a failing Swift assertion or a green full run.
- Current gaps and acceptance are in [Feature backlog](FEATURE_BACKLOG.md),
  [Native migration delivery](NATIVE_MIGRATION_DELIVERY.md), and
  [Release readiness](RELEASE_READINESS.md). First prove the actual Download
  workspace can complete an isolated transfer through its selection and
  confirmation path. The published hosted-smoke changes exercise its handlers
  with a generated loopback fixture. The exact Swift files built on
  [hosted Intel macOS run 51619065767](https://github.com/MES30004E/mediagrabber/actions/runs/51619065767).
  The signed Apple Silicon packaged run still needs to exercise the new
  transfer path. The gate requires journal recovery, verified Library
  import and the completed transfer row in the mounted History table.
  The published branch enables reviewed downloads for a staged
  embedded-worker bundle that declares the capability, and removes the
  smoke-only permission bypass.
  [Intel run 51620399009](https://github.com/MES30004E/mediagrabber/actions/runs/51620399009)
  built the app and passed the focused policy test (one test, zero failures).
  Local packaging/backend checks passed 161 tests and nine protocol
  fixtures. This is not a signed-package transfer or Finder-launch result.
- The published History smoke matches the transfer by its recovered
  attempt ID and waits for the completed row to mount in both capture
  appearances. The packaging verifier rejects missing or duplicate
  History evidence. [Intel build 51621146243](https://github.com/MES30004E/mediagrabber/actions/runs/51621146243)
  compiled the exact Swift files and passed the focused bundle policy test.
  It did not execute the signed packaged GUI smoke.
  The full local Python suite on this follow-up ran 1,352 tests: 1,331
  passed and the same 21 previously recorded Keychain and `/bin/ps`
  permission cases failed. No failures were skipped or reclassified.
- The local archive verifier now checks the boolean Download capability and
  requires an owner-executable bundled worker for embedded-media previews.
  It checks the original bundle and extracted copy and does not replace
  macOS signature, actual worker launch, or real transfer checks.
  All 46 focused packaging tests passed. The full local suite reported
  1,338 passed and the same 21 Keychain and `/bin/ps` permission failures.
- The native package workflow embeds the existing checksum-verified
  Node runtime and preserves its license through archive extraction. The
  extracted worker must run its own Node with a minimal environment; a
  runtime found only on PATH does not pass. This is an offline prerequisite
  for player JavaScript, not proof of JS challenge resolution, a bundled
  provider server, or live extraction. The Python fallback and provider
  submodule are unchanged. Local checks: 79 focused tests, nine protocol
  fixtures, and the workflow's shell syntax passed. The full local suite
  reported 1,340 passed and the same 21 Keychain and `/bin/ps` permission
  failures; no tests were skipped.
- The follow-up verifies both solver assets through yt-dlp's package loader
  and rejects an installed solver outside the worker's extraction path. It
  also puts native signed-package verification on the same Apple Silicon
  runner as the Swift build and tests. Linux and frozen fallback packaging
  remain independent gates. Local verification: 68 focused tests, nine
  shared protocol fixtures and all workflow shell syntax passed. Full
  local suite: 1,342 passed, 21 previously recorded environment failures,
  no skips. No release or upload is added.
- Native Watch Later preflight now reports authentication required before
  extraction in an explicitly public review. The native workspace reuses
  its existing Authentication disclosure; it does not read or choose a
  browser on the user's behalf. Python protocol, worker and auth checks:
  132 passed; the real worker returned correlated authentication-required
  and terminal failure events before shutting down cleanly. Full local
  suite: 1,348 passed and the same 21 environment failures. The new Swift
  review regression awaits hosted verification.
- Native Download now offers an explicit one-review choice to reuse an
  existing YouTube Companion session. Keychain access stays in the worker;
  it rejects non-YouTube requests before reading storage, does not switch
  authentication on enqueue, and never falls back when the saved session
  cannot be used. Synthetic sessions passed the 164 focused worker/auth
  tests and nine protocol fixtures. Full local suite: 1,357 passed and the
  same 21 Keychain/`/bin/ps` permission failures, with no skips. Native
  onboarding, capture, persistent session management and the hosted Swift
  checks for this change are open.
- The signed native preview now stages the five named Chrome assets and
  an independent `MediaGrabberCompanionHost` without changing the pinned
  extension ID or fallback wrapper. The relocated preview must pass strict
  signing and the existing five offline framing probes, with a temporary
  home and no automatic browser registration. This is a packaging step
  toward native onboarding, not a completed Connect/capture workflow.
  Local: 56 focused tests and nine protocol fixtures passed. Full suite:
  1,363 passed and the same 21 local permission failures, with no skips.
- The native Authentication panel can explicitly register the bundled
  Chrome helper and reveal the Companion folder. The registrar validates
  the extension's existing identity and reuses the fallback ownership
  checks. The package gate exercises the wrapper in a temporary home.
  Chrome extension install, capture consent and session management stay
  separate; no real browser or Keychain was accessed for registration tests.
  Local verification: 97 focused tests and nine protocol fixtures passed;
  the full suite reported 1,373 passed and the same 21 local permission
  failures. The registration UI and frozen wrapper require hosted validation.
- Native Companion now also arms a five-minute capture with explicit consent
  and polls or cancels only that operation. An active request is not replaced.
  Swift sees only a capture ID and status, and distinguishes a saved session
  from verified account access. The local lifecycle fixture used a synthetic
  in-memory store; the frozen check arms and cancels in a temporary home
  without sending cookies. Real Chrome capture, Keychain consent, session
  management and Disconnect are not qualified by this check.
  Local: 99 focused tests and nine protocol fixtures passed; full suite:
  1,375 passed and the same 21 local permission failures, no skips.
- Native Disconnect uses the shared storage path after explicit confirmation.
  Synthetic storage tests cover success, denial and a busy writer; no real
  Keychain session or Chrome registration was removed. Hosted UI and real
  Keychain acceptance remain outstanding. Local: 74 focused tests and nine
  protocol fixtures passed. Full suite: 1,377 passed and the same 21 local
  permission failures, no skips.
- User-facing Companion rejection now names MediaGrabber. Native recovery
  directs a saved session back to the native capture controls; batch failures
  no longer tell all users to switch to browser cookies. Legacy support paths,
  browser registration and Keychain identifiers were not renamed.
  Local: 102 focused tests and nine protocol fixtures passed; full suite:
  1,378 passed and the same 21 local permission failures, no skips.
- Native Library now checks the selected local reference off the main actor
  before asking Quick Look for a thumbnail. Availability is separate from
  verified playback; a changed selection, catalog revision, or mount event
  invalidates the result. A new XCTest exercises missing, restored and
  nonlocal files. This Swift follow-up awaits hosted testing. Local packaging
  and capture checks: 54 passed; nine protocol fixtures matched. Full Python
  suite: 1,378 passed and the same 21 local permission failures, no skips.
- An unavailable selected Library entry can now open Locate File directly.
  The picker retains its original target and the app checks candidate
  playability and rechecks the old path before writing. Only the Library
  reference changes: no media, History or duplicate-prevention records are
  touched. The new Swift regression for a restored original awaits CI.
  Local: 61 package and capture tests passed, nine shared protocol fixtures
  matched, and the full Python suite had 1,378 passes and the same 21 local
  permission failures, with no skips.
- Preserve unrelated untracked native screen review and October plan drafts.
  No local Apple build tools, real accounts, install, main merge, or release.

## Historical fallback handover — 7 December 2026

Updated 2026-12-07. Active programme: Full Product Completion Mission; scope and
approval limits in PRODUCT_SPEC/FEATURE_BACKLOG/RELEASE_READINESS.

- Branch: `improvement/download-reliability`.
- Last qualified/published product source: `96a918040a81daf0d9bcf4d63aff3d7d42d99a92`.
- Hosted run47795430893 attempt2: all jobs passed; strict actual frozen reports
  revalidated. QA_MATRIX lists counts/limits. No release/installation.
- Main remains6a024ec97d2521beed1c6cce2752aaa605425390; Swift bridge remains
  b603921f92dcf5238e6451ba46346ebe450bedfb; provider remains
  7608dd51ee813b48cf9a6d68c6e42cb197ce10e0. Do not reset/repin/merge them.
- At mission start: two owned uncommitted evidence updates in FEATURE_BACKLOG
  and UI_CORRECTNESS. Preserve unrelated untracked October4/18 analysis-preview
  drafts. New mission documentation and scheduler work may be newer than this
  checkpoint: inspect actual status/diff/HEAD before resuming, never assume clean.

## Exact next work

1. Old UI correctness evidence is closed with the verified final package result.
2. New P0 scheduler correction implemented and independently reviewed: capacity
   before snapshots, separate budgets/FIFO/captured inputs/activity preserved.
   RED12/1 → focused72/native13/full1,030pass169.54s, no skips. Paired idle5000
   median100.77→.279ms; no broad freeze claim. Published380e62b/run42382032289:
   Linux1,030/native92/backend60/Swift25/protocol9/JS10 and final package passed.
   380/e2f remain earlier qualified rollbacks; latest is b91 below.
3. Restart fix implemented: optional validated stable anchor and unique siblings.
   Keep old legacy nesting untouched; never derive ownership by stripping folder
   names. Cleanup still sees the current attempt before the new destination is
   assigned.23RED→56focused/39native/full1,055pass204.60s/no skips; independent
   review no blocker; committedbd17a36 after history/provider/index audit.
   Published with b91faf2; exact hosted packaging qualification passed.
   New RESTART_DESTINATIONS.md defines behavior and limits.
4. bd17a36 and hidden-History b91faf2 are published. Deferral is separately
   reviewed:6RED/2pass→48History
   tests/178expandednative/full1,063pass153.09s/no skips. Same-fixture5000×5queries5→0,
   cellwrites175000→0,median379.26→.0013ms. HISTORY_DEFERRAL.md records scope.
   Run42383941374: Linux1,063/JS10, macnative178/backend60/Swift25/protocol9 pass;
   packaged job128438124731 passed; strict actual four-size reports revalidated.
   Archive/replacement/signature/source-unchanged checks passed, no publication.
   Visible History/first stale-cell destruction and long-lived retention remain;
   distinguish diagnostic payload comparisons from actual app work.
5. B4 one-shot inspector/context-menu and failed-task-callback ownership fixes
   published fc230cf870a78e40602fc3e9b7fbfb3d84b895f5 after audit. EPHEMERAL_LIFECYCLE.md records RED proof/limits.
   Focused57/Cocoa23/expandednative201/full1,074passed150.24s, no skips; independent
   review11pass/no blocker; JS10/protocol9/pipcheck pass. Run42385548457: native201,
   backend60/Swift25/protocol9 and Linux1,074/JS10 passed; package also passed,
   actual reports revalidated. These are
   narrow ownership fixes, not total RSS/leak or original freeze acceptance.
6. B5/B6 are published as4dd309b3ad3a21e9a45930fa20ed0dd568601197, followed by
   documentation8d799de, after history/provider/exact-index audit. Torrent markers prune
   only after successful DB removal; full1,084passed156.41s. Live console filtering
   avoids100full scans/1million entries for100messages at10k-buffer occupancy.
   Thirteen UI RED regressions→65related/native65/independent50pass; final full
   1,133passed156.73s/no skips. Exact8d799/run42387405469 attempt1 now verified:
   Linux1,133/JS10; macnative261/backend60/Swift25/protocol9; final package passed.
   Actual four-size/two-cycle reports revalidated; replacement/archive/signature
   gates passed, publication_approved false. No whole progress-backlog/freeze claim.
7. NATIVE_WORKFLOW_RESEARCH.md contains preliminary official source evidence,
   not an approved redesign. Refero subscription unavailable; no subscription
   changes. Continue mission milestones; real design proposals precede major UI,
   actual playback precedes Viewer acceptance, live private QA needs the user.
8. PROGRESS_DELIVERY_OBSERVATIONS.md records real-hook synthetic delivery and
   eight800-item ownership cycles. No coalescing implemented or live-freeze closure.
9. User confirmed duplicate policy and delegated archive structure. Engineering
   chose independent indexed tables in current SQLite. Proposed design:
   `superpowers/specs/2026-12-07-download-archive-design.md`; independent builder
   review found only the changed-file mismatch case, now resolved conservatively.
   Await user approval before implementation/writing the implementation plan.
   Main proposals to highlight: content-level duplicate defaults across formats,
   unique fresh-attempt directories, full hash once then unchanged-stat fast path,
   explicit hold on uncertain/changed files. No archive product code exists.
10. While Q08 awaits user approval, independent P0 work found that the frozen
    collection diagnostic includes expensive validation itself. Guarded cProfile
    at5,000:17.20s total/10.46s verified_reload; never add overlapping cumulative
    values or equate these with production latency. No diagnostic gates changed.
    B7 visible History allocation fix is implemented: cached visible rows,
    same-order changed-cell replacement, failure invalidation and read-only cells.
    New test_history_incremental.py plus deferred fault fixture adjustment and
    native CI inclusion. Focused55/native55pass, independent reviewer blocker
    resolved. First full sandbox run1,118pass/21native-access failures; approved
    final full1,140passed180.57s/five existing warnings/no skips, JS10/protocol9/
    pipcheck pass. Published96a9180 is now qualified by run47795430893 attempt2:
    Linux1,140/JS10; macnative268/backend60/Swift25/protocol9; full package gates.
    Attempt1 package job cancelled after15minutes without acquiring a runner,
    GitHub internal-server/runner-acquisition errors. Failed-job-only retry
    succeeded unchanged. Actual reports/logs inspected; no test skips or local build.
    Latest5,000 frozen diagnostic still has2.025494s original/3.131729–3.629871s
    collection gaps and433.42MiB peak, not broad responsiveness/leak acceptance.
    HISTORY_CELL_REUSE.md adds isolated SQLite attribution: at5,000, full-job
    reconstruction125–128ms dominates fetch7–13ms; a lightweight persisted display
    read path was the next candidate; B8 below implements it locally. Preserve exact query semantics.
    Qualification documentation may be locally newer than published product
    source; inspect status/HEAD/remote and retain the two unrelated October drafts.
11. B8 read-path change is locally implemented after profiling: Database now has
    search_history_rows using the same SQL/Python JSON decoder, complete records
    project directly into immutable HistoryRow; legacy/nonstandard use existing
    full decoder. No schema/cache/auth/queue recovery changes. SQLite JSON
    prototype rejected for duplicate-key semantic differences. New19RED cases,
    additional invalid-status mutation RED,82focused/native passed; independent
    review no blocker. Paired5000callback221.74→52.51ms, no whole-freeze claim.
    Full1,160passed155.27s/five existing warnings/no skips; hosted QA pending.
    Inspect current status/HEAD/remote before committing or pushing. Include
    qualification-doc commit410f9b8
    with the next reviewed source push; don't overwrite the two October drafts.

Use project Python, isolated test data and the standalone Git if Apple's Git is
licence-gated. No local build/sign/admin tools. Security gates before every push;
same exact-source hosted checks after a meaningful implementation checkpoint,
not repeated rebuilding of unchanged successful artefacts.
