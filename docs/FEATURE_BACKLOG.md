# MediaGrabber feature backlog and qualification ledger

Updated 2026-12-07. This extends, rather than replaces, the Reliable Downloads,
Better UX and Public Releases master goal. The Critical UX, Scalability and
Architecture Addendum changes the implementation order below. An existing helper,
passing unit test or metadata inspector is not evidence of a finished feature.

## Active mission — native Swift product

The corrected goal makes Swift the shipping macOS frontend. Direction A (one
workspace with staged controls) is selected. The validated Python/PySide6 app is
a fallback and behavioral reference, not the target of the professional redesign.
See [Native migration delivery](NATIVE_MIGRATION_DELIVERY.md) for the native
milestones and evidence gates. All feature rows below remain in force; their old
Qt component pointers describe existing evidence, not a mandate to build two
frontends. In particular, playback V02 now evaluates AVFoundation/AVKit rather
than Qt as the primary native player.

### Native checkpoints and open acceptance

- **Q08:** Hosted Intel macOS reproduced and then passed the mixed-history
  regression: a verified native copy is skipped even when an older fallback
  copy is on unavailable storage. This covers native batch review, not
  external-drive or large-archive qualification. The normal workflow for
  `424d7ef` is [run 51617247873](https://github.com/MES30004E/mediagrabber/actions/runs/51617247873).
- **D01 / F01 / R03:** The signed bundle has verified the transfer service
  with synthetic loopback media. That smoke invokes the reviewed-transfer
  service directly. The normal Download workspace cannot start a transfer
  without the debug opt-in, even in the media-enabled bundle. Acceptance
  requires the actual Download workspace to analyse, select, confirm a
  destination, finish a safe synthetic transfer, and show its retained
  History entry from isolated state without development environment options.
  Keep the analysis-only bundle non-transferring and the Python fallback intact.
  Pending hosted verification: the packaging workflow now requires a
  distinct result from the mounted workspace in its debug smoke mode. The
  fixture supplies a loopback input and picker result; normal workspace
  handlers perform analysis, selection, confirmation and the transfer.
  This does not exercise OS picker gestures or enable normal-launch transfers.
- **RB01 / U02:** Bundled metadata and icon checks are not a visual inspection
  of the Dock, window, About panel, or fullscreen interface. Automated
  captures do not qualify human interaction or layout. See the
  [release evidence](RELEASE_READINESS.md) for the rendered sizes and scope.

## Historical mission — 7 November 2026

The Full Product Completion Mission supersedes the earlier execution order, not
its requirements. Work through A baseline → B P0 stability/queue completion →
C researched native redesign/rebrand → D real Library playback → E rich download
capabilities → F scoped authentication/onboarding → G updates/distribution →
H full acceptance. Continue eligible work; releases, installation, live accounts
and protected branches retain their approval boundaries.

`PRODUCT_SPEC.md` defines workflows; `QA_MATRIX.md` maps evidence;
`RELEASE_READINESS.md` records distribution blockers; `CURRENT_ARCHITECTURE.md`
remains the component map. `UI_DESIGN_SYSTEM.md` distinguishes established repair
rules from unapproved redesign. `HANDOVER.md` is the concise resume point.
Feature rows below are authoritative; narrative checkpoint entries are historical
evidence, not current completion status. No complete product feature is promoted
to Verified solely because the baseline CI passed.

## Retained product steering — 2 November 2026

Definitive vision: **MediaGrabber — simple by default, powerful when needed**,
combining approachable paste/select/download with capable queue/library/auth/media
controls. The Product Quality/UI/UX steering directive extends every row below;
it does not reset this project or authorize a speculative rewrite.

Execution order after safely finishing/qualifying the current collection work:

1. **A: UI correctness/usability.** Real child/table/menu/dialog/splitter/dynamic
   theme propagation (Light/Dark/System), contrast/focus/disabled states, responsive
   layout and persisted geometry/panels/sidebar. Restore direct **Clear Completed**,
   discoverable clear cancelled/failed/selected/current collection, cancel group,
   retry failed/restart selected; one concise confirmation/keep-files default.
   Prioritize titles/filenames, useful queue space, contextual details and human
   wording. No misleading progress when totals are uncertain.
2. **B: design-first native redesign.** Research Stacher/ClipGrab and official
   macOS/Qt guidance; create UI_DESIGN_SYSTEM.md plus coherent Download/Queue/
   Library/History/Settings visual proposals, alternatives/rationale, then approved
   incremental reusable components. No generic decorative dashboard, no web rewrite.
3. **C: public rebrand.** Visible **MediaGrabber** in window/sidebar/About/menus/
   notifications/help/extension/archive/release names, original icon retained.
   Preserve internal package/data/preferences/history/Keychain/native host/extension
   identity and sessions. Test compatibility, never silently create an empty profile.
4. **D: actual viewer/media UX.** Browsable local thumbnails/video/audio playback,
   timeline/seek/volume/mute/fullscreen/tracks/search/sort/filter/Finder/fallback;
   distinct from playlist thumbnail/duration and Inspect Video metadata.
5. **E: all remaining functionality/release readiness.** Auth/Watch Later, Companion
   first run, multi-site sessions/Tor/privacy, formats/languages/subtitles/QuickTime,
   dedup/archive, recovery, components/self-update/rollback/controlled releases.

Each screen/major interaction needs actual behavior, keyboard/states/themes,
900x650/1180x820/1440x900/native fullscreen screenshots inspected, focused/full
tests, performance/RSS/workers/SQL/thumbnail/scroll/shutdown/relaunch evidence and
relevant hosted frozen qualification. Offscreen renders are not native acceptance.
Long-running retention and UI stalls remain release blockers. Every checkpoint
report must list unfinished work, not replace the roadmap with an activity log.
Preferred eventual dist/MediaGrabber.app on exFAT remains unresolved/untested;
no install, Desktop launcher, protected merge, release or personal credential
changes approved. Existing public-push security gates and no-local-Apple/admin
restrictions remain. Live account/media tests need explicit user participation.

## Current checkpoint and restrictions

- New mission B1 scheduler correction published380e62b/run42382032289:
  capacity-before-snapshot preserves independent budgets/FIFO/route snapshots.
  Focused72/native13/full1,030pass169.54s, JS10/protocol9/pipcheck, no skips;
  independent review no blocker. Paired idle5000median100.77→.279ms,800
  15.59→.053ms. See DISPATCH_CAPACITY.md; remaining O(N) scan/history/retention
  remain open. Hosted Linux1,030/native92/backend60/Swift25/protocol9/JS10 passed;
  packaged checks also passed attempt1: strict four-size/two-cycle reports,
  tools/protocol/replacement/archive validated. Do not equate this with whole P0 acceptance.
- B2 restart nesting fix published bd17a36: validated optional persisted anchor
  chooses fresh siblings; cleanup stays current-attempt-only. Legacy folders are
  not moved or heuristically flattened.23RED→56focused/39native pass; independent
  review no blocker. Full1,055pass204.60s/5existingwarnings/no skips; JS10/protocol9/
  pipcheck pass. Exact b91/run42383941374 passed all hosted jobs.
  See RESTART_DESTINATIONS.md; Q05 remains broader than this narrow correction.
- B3 hidden-History work published b91faf2: skip queries/cell allocation while
  another page is selected, release stale hidden rows/cache, render persisted
  data on first dirty revisit without invalidating clean revisits.6RED/2pass→
  History48pass4.57s; expanded native178pass50.97s; independent review no blocker.
  Full1,063pass153.09s/5existingwarnings/no skips; exact hosted passed. Paired5000×5: queries5→0,
  cell writes175,000→0; median379.26→.0013ms. Visible rendering/first stale-cell
  destruction/total retention remain open. See HISTORY_DEFERRAL.md.
- B4 one-shot UI/failed-callback retention correction implemented and reviewed:
  closed inspectors/context menus release captured items/jobs; stopped threads
  and completion signals finalize even when a callback raises (error preserved).
  Original8UI cases and stopped-task regression RED;57focused/23Cocoa lifecycle/
  201expanded native passed. Full1,074passed150.24s/5existing warnings/no skips;
  independent11pass/no blocker; JS10/protocol9/pipcheck pass. Published fc230cf;
  run42385548457 passed all jobs. EPHEMERAL_LIFECYCLE.md records narrow scope;
  broader Q11 memory acceptance remains open.
- B5 torrent console markers now follow actual persisted job removal, including
  deferred/cleanup paths; failed/active/scope-changed entries retain state.
  Four RED/six pass →74related/native10/independent10; full1,084passed156.41s,
  five existing warnings/no skips. Historical console events are preserved.
- B6 live console delivery uses the same filter predicate on one event instead
  of scanning retained history.13RED/37pass →65related/native65/independent50.
  Paired10k-buffer/100appends: history scans100→0, median1.522→.218ms,
  burst169.23→23.61ms; text identical. CONSOLE_DELIVERY.md records limits.
  Full1,133passed156.73s/five existing warnings/no skips. B5/B6 published in
  8d799de and qualified by run42387405469 attempt1; no whole-freeze/leak claim.
- Real-hook and eight-cycle ownership evidence: PROGRESS_DELIVERY_OBSERVATIONS.md.
  No coalescing was introduced from these small positive synthetic probes.
- B7 visible History cell reuse is published and narrowly qualified in96a9180:
  unchanged row identities/order retain cells, changed fields replace only their
  cells, partial render failure discards snapshots, hidden invalidation releases
  them. History is explicitly read-only. Three allocation regressions and one
  actual-editor regression were RED; independent review issue resolved.
  HISTORY_CELL_REUSE.md records paired5,000-row writes35,000→1 and median callback
  271.67→210.37ms; full DB-read cost remains. Focused55/native55/full1,140passed
  180.57s/five existing warnings/no skips; JS10/protocol9/pipcheck pass. Exact-source
  hosted run47795430893 attempt2 passed all jobs: Linux1,140/JS10, native268,
  backend60/Swift25/protocol9 and strict frozen/archive gates. Attempt1's package
  job failed to acquire a hosted runner; only unsuccessful jobs were retried.
  First sandbox-only access failures are documented, not hidden.
- Q08 policy confirmed; user delegated structure, engineering chose independent
  indexed archive tables in existing SQLite. Proposed design awaiting approval:
  `superpowers/specs/2026-12-07-download-archive-design.md`. No archive code yet.
- B8 History display reads now bypass full transfer-model construction for
  complete records, retain Python JSON/SQL semantics and legacy decoder fallback.
  No schema/cache changes. Initial19RED; review-requested malformed-status guard
  regression also RED under mutation. Focused82/native82passed; JS10/protocol9/
  pipcheck pass. Paired5000callback median221.74→52.51ms, reads217.59→49.37ms,
  same3queries/1cell write per callback; no full-freeze claim. Full1,160passed
  155.27s/five existing warnings/no skips; exact-source hosted QA pending.
  See HISTORY_CELL_REUSE.md. Q01/Q11 remain In Progress.

- Development branch: `improvement/download-reliability`. Latest qualified source
  baseline: `96a918040a81daf0d9bcf4d63aff3d7d42d99a92`, run `47795430893`,
  attempt 2; all jobs passed. Linux 1,140 + JS 10; macOS native UI 268,
  backend 60, Swift 25 and protocol 9. Actual frozen four-size/two-cycle reports
  also passed the shipped strict verifier. Replacement/backup, extracted launch,
  unchanged bundle and strict signatures passed. Archive 142,152,360 bytes,
  SHA256 `8f7e4124330de2871370317f795ec179a2239ba7d71394ae58b5c4cf3ffe4254`.
  Earlier380/e2f3ea3/9ed1082 remain rollback points. No release asset uploaded or installed.
- Earlier Canvas failure (`40989481899`, extracted `ImageData.o`) was fixed by
  staging only the required `canvas.node` before normal signing (`9a06044`).
  Strict signature verification was not bypassed. Later green runs include this
  fix, atomic admission (`223737b`), bounded status actions (`d5b3365`) and
  keep-files removal (`90e3d3b`). Detailed evidence remains in QUEUE_SCALE.md.
- Asynchronous owned-file removal checkpoint: **646 Python tests passed
  in22.62s**, JS10/protocol9 matched, pip check clean. FileRemovalService admits
  one owned worker with at most32 copied jobs; GUI owns persistence and counts.
  Stop immediately reports pending work, finishes the admitted slice and stops
  future slices. Partial filesystem/DB failure retains entries; shutdown retains
  uncertainty evidence and still drains workers after a marker-persistence error.
  Entire confirmed removal snapshots supersede earlier pending restarts.
- Synthetic cleanup100/800/1,000/5,000 probes pass with one confirmation, one
  cleanup worker and zero GUI cleanup calls; no actual user files touched.
  The paint follow-up passed the exact hosted run above. Native crash classification,
  real Trash/cross-volume QA, broader memory work, bulk restart and collections
  remain unfinished; no broad crash/scale/release acceptance is implied.
- Queue-only QTableView/immutable presentation model/native proxy/painted progress
  now replace per-row queue items/widgets. In-place changes and incremental row
  operations preserve UUIDs; one progress callback presents/notifies one queue row.
  Full local **664 tests passed24.08s**, JS10/protocol9/pip check clean. Independent
  review ran10 model tests and500 randomized model/proxy transitions; one Important
  first-population sizing defect was reproduced RED and fixed in all3views.
- Paired isolated423160a/current synthetic probes:5,000 peak RSS383.06→278.77MiB,
  enqueue0.885→0.589s;800 peak180.19→158.73MiB. Queue progress widgetsN→0.
  This does not fix history/playlist allocations, leaks or native crashes. Two
  real progress callbacks still take~0.45s at5,000 despite targeted queue updates;
  profile attributes0.530/0.537s to full history refresh (10000decoded jobs,
  70000cell writes). Detailed evidence in QUEUE_SCALE.
- Offscreen synthetic1180x820 light/dark queue renders were captured and inspected.
  Dark theme switching leaves stale light child/table palettes; reproduced also
  on the exported423160a baseline, not claimed introduced/fixed by this model.
  No professional redesign/mockup/native fullscreen acceptance is supplied.
- Render acceptance caught horizontal cells painting vertical progress fill despite
  correct percentage text. Missing Qt State_Horizontal and layout direction now
  have real Fusion pixel geometry tests, LTR/RTL both observed RED→GREEN.
  Full local **666passed22.30s**, JS10/protocol9/pipcheck clean. Updated Light
  render inspected; this narrow follow-up also passed hosted run41169869112.
- Hosted-tested native queue diagnostic: share the real synthetic GUI/SQLite/owned-
  worker exercise between source benchmark and opt-in frozen startup checker.
  Four sizes100/800/1000/5000, two cycles each; source CLI matrix passes. Reports
  require exact persisted counts, two workers, zero final owners, one keep-files
  confirmation/cycle, no per-row widgets and measured RSS/thread/heartbeat/SQL.
  No personal data/network/Keychain/real deletion; native crash traces are bounded
  and redacted. Exactrun41172016114 passes the frozen Cocoa matrix; real transfers,
  restart of the process, leak and user crash classification remain open.
  Review fixes require actual cancellation acknowledgements/zero worker errors,
  independent read-only SQLite visibility plus positive write commits, and retain
  late teardown abort stacks. Full local702passed46.87s, extension10/protocol9
  and pip check clean; no skips. Breadcrumb retention/long-stderr trace scanning
  are deferred diagnostic improvements, not silent qualifications.
- User clarification2026-10-31: the reported large-queue incident left its window
  open but frozen, not an observed quit/crash dialog. Prioritize main-thread stall
  investigation. This is not proof of one cause or absence of every native fault.
- Hosted-tested history hot-path correction, exact4c34124/run41206020420:
  immutable seven-column/order snapshots
  avoid SQL/history-cell rebuilding for progress/bytes/speed/ETA alone. Existing
  SQL filters and explicit metadata/status refresh stay unchanged. History still
  uses QTableWidget; full model migration/other bottlenecks remain. Initial tests
  also exposed two invalid assumptions that Tor Browser's9150/9151 were free;
  synthetic owned-port tests now retain real reservation/exclusion coverage without
  stopping the user's Tor process. No test skips or production Tor changes.
  Review's two Important stale-state findings are fixed with dirty-state/explicit-
  writer invalidation and13RED→GREEN regressions. Full742passed62.14s; focused
  history/bulk75passed8.85s; extension10/protocol9/pipcheck/shellsyntax clean.
  Final paired5,000 steady callbacks0.505451→0.000969s;2history queries/70,000
  cells→0/0, while2writes/2commits remain. Single paired observations, not full
  freeze/live-media/memory acceptance. Native5000probe still measured1.36s max
  operation gap; first unseen-status callback still queries history once.
- Hosted-tested Q04 queue selection, exact72fd947/run41210675065: native kind/status/literal-search filters,
  explicit all/filtered/viewport/none/status scopes and truthful counts/details.
  Hidden memory cannot enter actions; None clears it; search/status do not format
  the source list.800/5000filtered keep-file removal targets/one prompt tested.
  Compact/standard real offscreen renders inspected; no P1 redesign acceptance.
  Existing frozen matrix now requires actual selection-control evidence, not just
  source tests. Full788passed57.77s, JS10/protocol9/pipcheckclean; independent
  review found no Critical/Important. Frozen100/800/1000/5000two-cycle checks
  passed exact scopes/UUIDs/zero selection SQL/owned tasks/one removal prompt.
  Native5,000reload still reached1.85s gap and retained RSS grew; not freeze/leak freedom.
  Deferred minor: open details-dialog caption can name the old selection or say
  removed when merely filtered out; body/action IDs remain correct. All rows kept.
- Hosted-tested narrow Q05 bulk restart: one native count/default-Keep confirmation,
  QueueRestart controller/one worker/32-job slices, stop owners before cleanup;
  durable Interrupted preparation before filesystem changes and atomic Waiting
  publication only after worker exit. Every restart uses a fresh child destination
  so unreported partials cannot silently resume (also safe for torrent fixed paths).
  Keep retains ALL old files (late temporary→final promotions can be unreported);
  unsafe output templates are refused before cleanup. Replace explicitly deletes only
  recorded in-root paths. Stop finishes admitted slice; failures/shutdown retain
  uncertainty. Actual compact-parent dialog captured/inspected. Review's three
  blocking findings fixed RED→GREEN (unsafe template, late final promotion and
  close persistence); full841passed82.04s/JS10/protocol9/pipcheckclean. New exact
  hosted restart matrix passed exact034efad/run41289264510; see BULK_RESTART.md.
- In-progress Q06/Q07 collections: persisted admission IDs, legacy source/title
  compatibility, incremental counts/reported-progress and native scope controls.
  Completed/cancelled/failed/whole-collection clear uses one keep-default dialog,
  shared bounded removal and post-modal/admission/owner-exit eligibility guards.
  Single fresh review's five Important completion/scope/partial-clear/unknown-
  progress/Unicode findings are fixed RED→GREEN; full post-fix900passed121.98s,
  native probe/verifier78passed5.19s; JS10/protocol9/pipcheck pass. Direct Clear
  Completed restored on primary split-button face, every scoped clear transactional,
  uncertain progress explicitly counted with no bar. Separate source four-size
  rerun passes but5,000 max gap remains1.670s. Compact/standard/unknown offscreen controls/menu inspected;
  compact113px queue viewport/layout limitations are not P1 acceptance. Final
  final primary-gate full suite902passed124.31s; exact hosted qualification
  failed at35cedea/run41383648798: actual macOS backend60/Swift25/build/drift9
  passed, Linux901passed/1failed at the5,000 startup diagnostic; packaged job
  skipped. Failure occurs in the second extra collection sequence after all18
  original measured stages. Investigate child report/classification before
  changing budgets or claiming flakiness; see QUEUE_COLLECTIONS.md.
- Actualc2f71fb/run41384694181 classified that failure as the shared diagnostic
  deadline (901passed/1failed); no product crash was established. Harness now
  accounts original queue and added collection work in independent cumulative90s
  budgets, with strict reported limits/elapsed validation. Original action allowance
  is not enlarged;11RED→GREEN cases/89focused tests pass. Full913passed127.90s,
  extension10/protocol9/pipcheck pass; hosted qualification pending. Next A
  implementation remains held until safe checkpoint.
- Follow-up **9ed1082/run41385802502 passed** all required jobs; actual complete
  logs and strict JSON reports inspected and rerun through the shipped verifier.
  All four frozen Cocoa sizes/two cycles retain18stages, selection/restart/membership,
  three group actions/four counted keep-clears, primary Clear Completed, zero
  external I/O attempts/final owners and independent persistence. Both original
  and additional-fixture cumulative limits remain90s. At5,000 actual totals:
  original71.394s/collection57.470s, explaining the former combined90s failure.
  This is functional/synthetic packaging qualification, **not scale/visual/release
  acceptance**: extra collection gaps800=.514/.589s,5000=4.217/4.817s;5,000peak
  449.36MiB/post-removal363.28→382.80MiB. Added fixture prevents paired retention
  comparison; long stalls/retention remain release blockers. No release/upload/install.
- Read-only real source Cocoa audit:39Light/Dark/System Download/Queue/History/
  Settings/queue-fullscreen captures with synthetic800jobs/zero external I/O.
  Native fullscreen1470x923; some1180x820/1440x900 requests clamped to814px high.
  Inspected frames confirm light sidebar/table and unreadable text/primary clear
  in Dark, oversized details/narrow title area; possible native progress placement
  defect remains unclassified. A five-frame temporary-process stylesheet-reapply
  experiment repairs child colors, not icon/layout/progress acceptance. No source
  theme fix shipped yet. Evidence in ignored collection plan workspace; next A
  must turn these into regressions/fixes and actual post-fix screenshot checks.
- Checkpoint A theme component now in local verification: application-owned
  actual-palette/QSS propagation, readable standard arrow/status/System captions
  and disabled button text; consumer tests and actual source Cocoa captures.
  See `UI_CORRECTNESS.md`. Layout/progress/dialog work and final full-checkpoint
  hosted qualification remain open; this is not a professional redesign/release.
- Native progress component locally verified: real Cocoa coordinate defect
  reproduced, track clipped/translated and numeric text rendered explicitly.
  Actual pixel checks now required by the shared frozen diagnostic/verifier;
  deliberate missing-origin/label mutations were rejected. Full948Python and
  29Cocoa tests pass locally; exact whole-A hosted/layout/performance QA remains.
- Checkpoint A responsive presentation/actions locally tested: collapsible sidebar,
  folded details, per-view custom columns/widths, useful destination names/safe
  full tooltips, readable running rates/long ETAs, wrapped connection status and
  explicit More actions with captured scope. Failed retry reuses the bounded
  service/auth policy and excludes owners;800/5000 late eligibility tests pass.
  Full978passed145.56s before final native menu-scope regression; final task/full-A
  qualification pending. No claim of solved stalls/retention or B/C/D/E completion.
  Final Task3 local precommit988passed142.97s/native45passed9.79s, zero skips;
  dialogs/performance/final review/exact hosted acceptance still outstanding.
- Checkpoint A dialogs locally repaired: actual800-count/defaultKeep/Cancel and
  real expanded diagnostic/button results verified (89focused/native8passed).
  System disabled-menu actual1.795:1 failure and lost dim-state distinction fixed
  with pixel regressions; full native consumer74passed26.88s. Hosted Cocoa step
  added; full final suite/review/security/push/exact hosted evidence still pending.
  Native Dark decorative question icon remains faint; original app icon unchanged.
  Final local999passed144.89s, native74passed26.88s, JS10/protocol9/pipcheck/shell
  syntax pass; no skips. Final review and exact hosted qualification remain gates.
- Final A review completed for9ed..18e: no Critical, one Important disabled
  QToolButton contrast gap and a minor invisible native clear-menu scope heading.
  Both reproduced RED and repaired without changing scope/execution. Native
  recapture additionally exposed unreadable System-dark sidebar AlternateBase;
  a presentation-only native-Window fallback and visible/hidden palette-arrival
  regressions pass. Final full local1,008passed197.65s; native83passed39.05s,
  five known test-only warnings each, zero skips. JS10/protocol9/pipcheck/shell
  syntax pass; fresh72captures0I/O/0owners. No second reviewer or hosted claim yet.
  Existing History header clipping, decorative Dark question icon, arbitrary
  localization/display/Qt6.7/hardware-focus, faint native placeholder hints and
  all live acceptance remain open.
- First A hosted run42376744385 on136afd1 failed native size cases (81pass/2fail),
  observed queue height286px vs400px at both requested larger window sizes.
  Backend60/protocol9 pass; investigating actual runner window/display geometry
  with unchanged test thresholds. Not flaky, skipped or qualified; frozen gate
  remains pending and no release/install is authorized.
- Diagnostic3e13dba/run42377309447 proves macOS screen clamp: actual content656px,
  frame684px matches available684px. Test keeps requested-size250/400px minima
  and permits only verified native-clamp accounting, with eight guard cases.
  Linux's1,007pass/one failure is genuine default All-view font-width overflow
  (702px columns/696px viewport), reproduced and locally fixed using bounded
  automatic progress width; full labels/title and explicit user widths retained.
  Native92passed34.19s; full1,017passed164.28s, no test skips.
- Corrected e2f3ea3/run42378146636 test jobs pass: hosted Linux1,017/JS10;
  macOSnative92/backend60/Swift25/protocol9. Exact-source72nativecaptures retain
  expected corrections,0externalattempts/owners. Packaged job stopped before
  compilation on a TLS handshake timeout fetching pinned media sources. One
  failed-job-only retry passed on unchanged source; no source/checksum/TLS checks
  relaxed. UI correctness checkpoint qualified within its documented scope.
  At5,000: original max gap1.033s, collection gaps2.430/2.472s, peak456.05MiB,
  post-removal355.08→384.06MiB. These remain P0 concerns, not leak/freeze freedom.
- Same-fixture local offscreen layout increment observation, a5eb8ab→current:
  5,000 max original gap.739→.756s, collection1.736→1.733s, peak370.03→372.95MiB;
  SQL26,279/633commits/25,004writes unchanged, max2owners/final0. Single isolated
  cycle, not native/leak/performance acceptance. Whole-fixture profile shows
  material diagnostic verification cost plus still-substantial application history/
  serialization work; do not label the measured extra gap solely as the user freeze.
- Preserve all existing edits and the unrelated October 4/18 migration drafts.
  Main remains `6a024ec97d2521beed1c6cce2752aaa605425390`; qualified Swift bridge
  remains `b603921f92dcf5238e6451ba46346ebe450bedfb`. No Swift Phase 3 work.
- Provider stays pinned at `7608dd51ee813b48cf9a6d68c6e42cb197ce10e0` (1.3.1).
- No local Xcode, xcodebuild, xcrun, sudo, licence acceptance, Homebrew or signing/
  packaging builds. Native qualification uses hosted macOS. No personal cookies,
  Keychain exports, live private playlists or private-media automated tests.
- Before every push: scan all app refs/reflogs/history, provider history and the
  exact index; triage every finding; verify Public repository metadata. No force
  push, merge to main, tag, release/asset publication or installation without the
  required explicit approval. Preserve the existing icon.
- Installation remains unresolved by user choice. Preserve the preferred external
  `dist` requirement; the latest addendum names `dist/MediaGrabber.app`, whereas
  the existing bundle is `Morgan Media Downloader.app`. No rename or alternate
  launcher is installed here. Rebranding implementation is authorized by the new
  mission, but installation is not. My Passport is exFAT; current framework
  symlinks require an explicitly resolved compatible deployment approach.

Status vocabulary: **Not Started / In Progress / Implemented / QA Pending /
Verified / Blocked**. Implemented describes connected source, QA Pending retains
missing acceptance, Verified requires the row's actual acceptance evidence, and
Blocked requires an external dependency. Historical Portable/Hosted-tested labels
describe only their recorded limited evidence. Priority comes from section/mission.
Dependencies include interface contracts and acceptance prerequisites, not a claim
that every prerequisite's whole feature must finish before synthetic work starts.
Paths below are repository-relative; each row retains its own remaining QA.

## P0: queue scale, crashes and proper batch operations

| ID / status | User story / acceptance criteria | Related code/tests now | Remaining work / QA | Dependencies |
| --- | --- | --- | --- | --- |
| Q01 In Progress | Synthetic 100/800/1,000/5,000-item analysis/enqueue/start/pause/cancel/remove/reload runs; classify UI stall/exception/native fault/OOM/unbounded work from evidence | `scripts/benchmark_queue.py`, `queue_check.py`, model/scale/bulk/history tests, `docs/QUEUE_SCALE.md` | Header/queue model fixes and native two-cycle matrix pass. User reports an open frozen window; no observed process crash. Capacity-before-copy scheduler correction locally tested (DISPATCH_CAPACITY.md); native `BatchScaleTests` runs 800 made-up items through the real worker to completion, stopped then relaunched, and paused then cancelled. Remaining history/playlist stalls, memory growth, long-run/live QA; do not claim a unique cause or leak freedom | A01 |
| Q02 QA Pending | Removing 800 selected jobs opens at most one confirmation, shows actual total and running/completed counts; Cancel changes nothing | `ui.py:remove_selected`, `_confirm_remove`; `test_queue_bulk.py` | One selected-ID snapshot/one native dialog, keep-files default, latest post-modal inventory and deferred active-removal tests now pass; native visual/realactive QA remains | Q03 |
| Q03 QA Pending | Default keeps files; optional deletion touches only verified job-owned paths; no wildcard destination deletion | `file_ownership.py`, `file_removal.py`, `ui.py`; ownership/service/bulk tests | One explicit decision;32 snapshots/one owned worker after transfer owners stop; successful cleanup precedes atomic DB removal. Temp-owned/foreign, stop/admission/DB/close failures tested; real Trash, cross-volume and realistic transfer races remain | Q09 |
| Q04 QA Pending | Select all/none/visible/filtered; select waiting/running/completed/failed/paused/cancelled jobs | `queue_selection.py`, native `BatchRun` and `BatchRunPanel`; selection/model/UI/packaged-gate tests; QUEUE_SELECTION.md | Exact72fd947/run41210675065 frozen fallback gates pass. Native Batch Items filters outcomes across pages and scopes selected actions to visible IDs. Hosted Swift and visual QA are pending; not a durable queue or full filter-selection parity | Q01 |
| Q05 In Progress | Pause/resume, cancel selected/collection, retry failed/selected, safe restart and removal remain asynchronous/bounded; report completed/failed/pending counts | `queue_batch.py`, `queue_restart.py`, `file_removal.py`, `ui.py`, `tasks.py`; Swift `BatchRun`, `ReviewedTransfer`, `BatchRunPanel`; batch/bulk/restart/destination tests | Exact034/run41289264510 bounded fallback controller gates pass; bd17a36 sibling-anchor fix local1,055/native39pass. Native batches now offer one confirmation for page selection or all waiting items, preserve an active transfer, and can finish a paused batch without another attempt. Hosted Swift/UI, durable queue recovery and real transfers remain open | Q03, Q09 |
| Q06 QA Pending | Clear collection, completed/cancelled and failed entries with safe default and one confirmation | `collection_controls.py`, `ui.py`, shared QueueBatch/FileRemoval; collection UI/native probe tests; QUEUE_COLLECTIONS.md | Exact9ed/run41385802502 confirms primary Clear Completed/current or All scope, actual counts/one keep-default choice, eligibility/atomicity/deferred errors; e2f native theme visibility now passes; realistic file/transfer QA remains | Q03, Q04 |
| Q07 In Progress | Collection grouping, group progress/status totals and bulk controls remain responsive | `queue_collections.py`, `collection_model.py`, `collection_controls.py`, immutable queue roles; pure/randomized/model/UI/frozen tests | Exact9ed native identities/aggregates/primary/actions/restart gates pass; uncertain denominator explicit. Bulk totals defer. Latest e2f native5,000extra gap2.472s and retention remain blockers; real transfer/visual acceptance pending. Minor name-only label refresh deferred | Q01, Q05, Q06 |
| Q08 In Progress | Stable content identity: verified existing skips, missing recovers, unavailable storage holds; Force/Relink preserve files/history | `media_identity.py`, `archive_file.py`, `archive_batch.py`, `archive_lease.py`, `database.py`, `backend/service.py`, Swift `TransferJournal` and `SharedArchiveReader`; `superpowers/specs/2026-12-07-download-archive-design.md` | Both apps share terminal evidence and an active identity lease for validated YouTube, Vimeo and Dailymotion video IDs. Native duplicate checks now retain only matching completed records, and reread only journal files that changed since the last scan, while still counting unrelated corruption. Each check still lists the whole folder. Exact hosted Swift, a persistent index, fallback relink UI, and real-site/external-volume/large-media QA remain open. Generic IDs and job UUIDs are not content identities | Q09 |
| Q09 In Progress | Interrupted jobs restore accurately; resume preserves compatible partials and completed outputs | `Database.load_jobs`, `downloader.py`, `file_ownership.py`; native `TransferJournal` and receipt-scoped fresh review | Native History preserves older batch summaries as newer batches rotate them and can stage supported recorded failures after relaunch. An interrupted batch saves its confirmed content identities, so unattempted items can join that fresh review, with choices made for individual items. Items without their own choice use the current batch defaults. It cannot resume partials. Hosted Swift/UI, durable native queue recovery, scale/relaunch and transaction fault injection remain open | A01 |
| Q10 In Progress | Batch quality/container/audio/subtitle defaults plus per-item overrides survive queueing/restart | `models.py`, `media_details.py`, `ui.py`; native `TransferPreferences`, `MediaGrabberApp`, `TransferPreferenceEditTests` | Native review can replace or clear overrides for selected rows on one page in one counted edit, preserving hidden rows and defaults. Choices for items with a stable content identity are saved with an unfinished batch and offered again after a fresh analysis. Hosted Swift/UI, choices for other items, mixed sources and large selected sets remain open | U05, Q05 |
| Q11 In Progress | Memory/worker/network queues stay bounded and UI interactive under 800 jobs; rate-aware retries, no retry storm | `tasks.py`, `ui.py:_dispatch`, `_refresh_queue`, downloader callbacks, thumbnails | Instrument before changing architecture; model/view where justified, dirty-ID updates, signal coalescing, bounded work and batch DB transactions; report measured deltas | Q01 |

## P1: professional native UX, architecture and real media viewing

| ID / status | User story / acceptance criteria | Related code/tests now | Remaining work / QA | Dependencies |
| --- | --- | --- | --- | --- |
| U01 In Progress | `docs/UI_DESIGN_SYSTEM.md` defines navigation, type, spacing/density, light/dark tokens, contrast/focus, controls/tables/progress/menus, states, resizing/fullscreen and destructive patterns | Native `MediaGrabberApp.swift`, `PreviewState.swift`; fallback `theme.py`, `ui_components.py`, `ui.py`, `settings_window.py` | Native Download stages Paste and browser-link drops without starting a transfer or replacing drafts silently. Hosted Swift and interactive compact/keyboard/browser review are pending; broader Direction A visual qualification remains open | Q01 |
| U02 In Progress | Real compact/standard/large/fullscreen screenshots in light/dark show readable, aligned unclipped UI; System, Light and Dark apply across the native app and survive relaunch | `NativeAppearance.swift`, `NativeWindowSmoke.swift`, `NATIVE_VISUAL_REVIEW.md`; fallback Cocoa theme/queue/paint checks in `UI_CORRECTNESS.md` | Earlier Cocoa fallback and native preview capture checks are historical evidence. Native Settings now exposes all three choices; exact hosted execution, actual Settings interaction and visual review, and broader display/fullscreen qualification remain open | U01 |
| U06 QA Pending | Direct Clear Completed, discoverable advanced bulk actions, concise counted dialogs, precise known/unknown progress and human-readable messages | Collection controls, More actions, real counted expandable-dialog and scoped batch tests | Direct control/More/keep-default dialogs implemented; final review fixes and exact e2f hosted QA pass. Broader UI jargon and release/live interactions remain | Q05, Q06 |
| RB01 In Progress | Visible MediaGrabber name everywhere, original icon retained, no data/session/extension identity loss | Native preview; fallback spec and archives use `MediaGrabber`, with compatibility checks for historical executable/archive names; legacy storage/extension identifiers unchanged | Hosted build/Dock/Finder/menu qualification and existing-state acceptance. Destination unresolved; no launcher/install now | U01, R03 |
| U03 QA Pending | Large analysed playlist has resizable remembered panels, collapsible options/preview, search, visible/all/none/invert, counts, keyboard/multi-selection | `ui.py`, `settings.py`; `test_playlist_workspace.py`; `docs/PLAYLIST_WORKSPACE.md` | 800–5,000 scale qualification and visual QA; current playlist table is still item-based | Q01, U01 |
| U04 QA Pending | Lazy playlist thumbnails and real duration reflect current selected video, avoid N requests and route fallback | `thumbnail_cache.py`, `ui.py`; `test_thumbnail_cache.py`, `test_playlist_workspace.py` | Distinct from viewer: real rendered thumbnail/duration QA, scrolling/large-list responsiveness, missing/slow/cancelled responses | U03 |
| U05 In Progress | On-demand per-video format/audio/language and manual/automatic subtitle metadata; only available controls; safe overrides | `media_details.py`, `media_details_dialog.py`, `formats.py`, `subtitle_mux.py`; native `ReviewedMediaDetails`, `TransferPreferenceControls`, `media.inspect` | Native inspection offers a required audio language or exact stream IDs per item; fresh transfer formats cannot substitute an explicit stream. Hosted Swift/UI and real authorized audio/subtitle output remain open; no automatic full-playlist inspection | D02 |
| V01 In Progress | Discoverable downloaded-media list with thumbnails, search/filter/sort and Finder open/reveal | Native `LocalPlaybackWorkspace`, `LibraryStore`, `LocalMediaCatalog`, verified History import | Explicit references, relink, and confirmed current-page bulk removal without deleting media. Hosted fixtures cover import and presentation; multi-select removal tests and mounted relink/reload still need hosted execution. Broader real-volume and large-catalog QA remains | Q08, U01 |
| V02 In Progress | Actual video/audio playback, play/pause/seek/volume/fullscreen, duration/timeline, available audio/subtitle choice | Native AVFoundation/AVKit player, `PlaybackTracks`, hosted muted PCM playback/seek smoke | Representative real codec/track, fullscreen, keyboard and release-package qualification remain; unsupported files can open in the default player | V01, R03 |
| A01 In Progress | Separate presentation/models, queue/batch service, execution/scheduling, auth/session, inspection/playback, persistence, updates and diagnostics with clear ownership | New `queue_model.py`, `display_format.py`, `queue_batch.py`, `file_removal.py`; existing backend helpers | GUI-owned model and bounded services separated, backend/DB unchanged. Continue debt register, typed/testable interfaces and measured remediation; no whole-project rewrite | Measured evidence |

## Download reliability and authentication (original highest-priority goal retained)

| ID / status | User story / acceptance criteria | Related code/tests now | Remaining work / QA | Dependencies |
| --- | --- | --- | --- | --- |
| D01 QA Pending | Authenticated individual extraction/download succeeds independently of flat playlist analysis | `downloader.py`, `yt_runtime.py`; `test_player_failure.py`, `test_downloader_diagnostics.py`; `docs/DOWNLOAD_RELIABILITY.md` | Upstream authenticated-player failure strongly matched; isolated verified nightly/provider imports qualified, **not** a live-account reproduction. User must explicitly validate authorised video, transfer and playback | D02, D03, AU01 |
| D02 QA Pending | Explicit auth preserved through analysis/format refresh/download/subtitles; no silent anonymous fallback; bounded HTTP403 refresh; precise stage/category | `auth.py`, `downloader.py`; `test_auth.py`, `test_player_failure.py`, `test_downloader_policy.py` | Verify live provider/token/player/format/transfer distinctions with user; retain one-retry bound, compiled per-item selectors and fresh IDs | AU01 |
| D03 QA Pending | Nightly reversible and separate from stable; JS/player runtime and pinned provider compatible | `yt_runtime.py`, `provider.py`; `test_yt_runtime.py`, `test_javascript_runtime.py`; runtime docs | Provider import is not generation success. Requalify runtime changes; stable remains rollback option; no unattended nightly activation | R01, R03 |
| AU01 QA Pending | Accounts truthfully separates extension/native host, consent, transfer, Keychain, verification, identity confirmation and downloader/provider readiness; redacted times/errors/recovery | `settings_window.py`, `youtube_companion/`, `keychain.py`; companion/storage/connection/settings tests; auth docs | Real browser/manual Incognito, Keychain session and user download acceptance; never invent account/channel identity | D02 synthetic contract |
| AU02 QA Pending | Successful managed import persists/activates only auth settings, without unrelated Apply; Cancel remains meaningful | `settings_window.py`, `youtube_companion/bridge.py`; `test_youtube_connection.py`, `test_settings_window.py` | Real UI workflow verification; nonce TTL/single-use/ownership and secure local storage remain required | AU01 |
| AU03 In Progress | Native Watch Later requires explicit authorized authentication; public requests stop before network lookup and cannot enqueue partial results; signed-in review retains its chosen mode | `backend/service.py`, `parsing.py`, `NativeAuthentication.swift`; `test_backend_service.py`, Swift `PreviewTests` | Offline Python preflight and real worker event sequence verified; hosted Swift regression, discoverable account guidance, live authorized playlist and transfer verification remain | D02, AU01 |
| AU04 In Progress | Explicitly reuse a saved YouTube Companion session for one native review and its downloads, with no browser/public fallback or cookies in IPC | `NativeAuthentication.swift`, `MediaGrabberApp.swift`, worker protocol/service and shared Companion Keychain storage; synthetic worker and Swift configuration tests | Hosted Swift and frozen worker capture/reuse QA, guided native onboarding, session management and authorized transfer acceptance remain | AU03, AU01, M03 |
| AU05 In Progress | Native guided Companion setup confirms user-level registration, verifies packaged extension identity, and leaves extension loading and Incognito approval to Chrome | `CompanionSetupControls.swift`, `youtube_companion/setup.py`, `check_packaged_companion.py`; temporary-home tests exercise registration plus five framed wrapper cases | Hosted Swift/UI and relocated frozen registration verification | AU04, F01 |
| AU06 In Progress | Native Companion capture requires explicit confirmation; allows one capture for five minutes, surfaces readiness and save outcome, and allows scoped cancellation without replacing another pending operation | `CompanionSetupControls.swift`, `capture_commands.py`, shared Companion controller; synthetic capture lifecycle tests and disposable frozen probe | Hosted native UI and frozen helper, live user-authorized Incognito capture and secure session verification remain open | AU05, M03 |
| AU07 In Progress | Explicit Disconnect removes only the shared saved session and pending capture state; does not sign out Chrome or unregister its helper | `CompanionSetupControls.swift`, `capture_commands.py`, shared controller and synthetic storage-success, denial and locked-writer tests | Hosted native UI and explicit user-authorized real Keychain validation; no hosted probe deletes a real entry | AU06, M03 |

## P2: multi-site, site-scoped privacy and first-run onboarding

Additional mission coverage: paste/drop/multiple/search inputs are included in
U03/M01; filename templates, destination, original/alternative audio, external or
embedded manual/automatic subtitles, cover artwork and chapters/metadata in U05/
Q10. QuickTime/Universal/Original plus existing local conversion remain supported
scope (`formats.py`, `compatibility.py`, `local_converter.py`; format/compatibility/
general/local converter tests), with real-output/platform QA still pending.

| ID / status | User story / acceptance criteria | Related code/tests now | Remaining work / QA | Dependencies |
| --- | --- | --- | --- | --- |
| M01 In Progress | yt-dlp Python API supports feasible single URLs/playlists/channels/collections/generic embedded sources/audio/quality/languages/subtitles/batch/archive; truthful unsupported/auth/DRM errors | `parsing.py`, `downloader.py`, `formats.py`; parsing/downloader/format tests | Research current official extractor capabilities and competitor workflows; representative controlled fixtures/site matrix, no universal-site/DRM-circumvention/Spotify encrypted-streaming claims | D02, U05 |
| M02 In Progress | Separate anonymous, YouTube Companion, supported browser-profile and Netscape imports; future consented domain-scoped capture; OAuth only officially supported | `auth.py`, `backend/service.py` (`auth.sources`, `auth.check`), `NativeAuthentication.swift`, `SignInControls.swift`; `test_backend_sign_in.py`, `SignInTests` | Native reviews choose public, browser with a named profile, cookie export or Companion, never combined and with no fallback. Synthetic tests show each profile sends only its own cookies and only to the matching site. Remaining: real-browser QA, consented capture for sites other than YouTube, least-privilege extension domains, officially supported OAuth only | M01, AU01 |
| M03 In Progress | Session-only in memory clears on exit; Remember securely in Keychain has expiry/reverification/Disconnect; No auth attaches none | `NativeAuthentication.swift` (`keepForWindow`, `SignInStatus`), `SignInControls.swift`; existing YouTube Keychain/session storage is not a generic site-account system | A sign-in lasts one review unless kept in memory for its window, and Check YouTube Sign-In reports accepted, rejected, missing and unreadable states. Remaining: remembering sites other than YouTube in Keychain with expiry and Disconnect; real-account QA; no cookie paste/DevTools extraction instructions | M02 |
| M04 QA Pending | Auth and network choice independent; consistent authorised Tor/proxy routing; personal login explicitly not anonymous; no silent Direct or circuit-rotation bypass | `network.py`, `managed_tor.py`, `auth.py`, `thumbnail_cache.py`; network/Tor tests | Inspect existing retry/circuit behavior against addendum, clear warning and explicit route-switch approval, synthetic routing/credential leak probes; real Tor/account use only explicit user validation | M02, M03 |
| F01 In Progress | First-run guides runtime, FFmpeg/probe, Companion/native host/manual Incognito, capture/verification, destination and optional network | `diagnostics.py`, `NativeReadinessCheck.swift`, native Settings, Companion setup and diagnostics tests | Native Setup and Download share an offline readiness check and result; Settings accepts an optional verified default folder without automatic dispatch or fallback. Hosted Swift, picker/relaunch/removable-drive and new-user packaged QA pending; end-to-end Companion setup/verification and network guidance remain open | AU01, R03 |
| M05 QA Pending | Spotify metadata→artist/title search→user-reviewed lawful source matches; aria2 separate from yt-dlp, no default torrent-over-Tor | `spotify.py`, `torrent.py`; `test_spotify.py`, `test_torrent.py` | Preserve existing scope while extending sites; no encrypted Spotify decryption, no false privacy guarantees; regression QA | Q09 |

## P2: components, application updates and controlled public releases

| ID / status | User story / acceptance criteria | Related code/tests now | Remaining work / QA | Dependencies |
| --- | --- | --- | --- | --- |
| R01 In Progress | Installed/latest/compatibility/check/update/error/rollback separately shown for app, stable/nightly yt-dlp, provider, FFmpeg/probe and Companion | Fallback `components.py`, `settings_window.py`, `yt_runtime.py`; native `DownloadReadiness.swift`, worker hello/ready test | Native Setup reports a bounded local yt-dlp package version separately from availability and tool presence; hosted packaged/UI verification pending. Native upstream checks/activation/rollback and remaining inventory are still open | R03 |
| R02 In Progress | Automatic reasonable checks/backoff + manual check; compatible integrity-checked activation; active-download snapshots | Component catalog and yt runtime timers; `test_components.py`, `test_yt_runtime.py` | App/provider/media/Companion activation not completed by catalog checks; no blind upstream HEAD pulls; test rate-limit/restart/offline/error states | R01 |
| R03 QA Pending | Apple Silicon app contains native host, Node/provider/Canvas, FFmpeg/probe/aria2; native protocol/media/Mach-O/Cocoa launch tests | `build_macos.sh`, specs, workflow, `scripts/check_packaged_*.py`, package tests; `docs/PACKAGED_*.md` | Preserve current successful narrow native gates; packaging qualification depends on exact run/commit; local licence-gated build prohibited | Q01, D03 |
| R04 QA Pending | Versioned archive preserves bundle/signature and launches after extraction, with manifest/checksums/notes; dev separate from stable | `app_archives.py`, `check_packaged_archive.py`; archive/probe tests; `docs/DEVELOPMENT_ARCHIVES.md` | Diagnostic0242 identifies Canvas compiler object; pre-signing runtime-only fix9a06044 passed strict native round-trip/launch in40991415616. No bypass/re-sign. Stable publication/trust, supported volumes and updater recovery still open | R03 |
| R05 In Progress | Public tokenless newer stable metadata/asset integrity/platform/OS checks; private cancellable staging; previous candidate preserved | Native `native_app_update.py`, `AppUpdater.swift`, `UpdateSettings.swift`; fallback `app_updates.py`, `settings_window.py`, stable archive policy; update transport/manager/UI tests; `docs/APP_UPDATES.md`; commit049c44d | Native Settings checks on request, downloads and verifies with separate native release files. Synthetic releases only. Releases must be signed with the key built into the app. Remaining: a real key and a qualified published release | R04 |
| R06 In Progress | Stop-coordinated replacement, durable crash recovery, previous working installation and rollback; no active-download replacement | Native `native_app_update.py`, `scripts/check_native_update.py`, `test_native_app_update.py`, `AppUpdaterTests`; fallback `app_installation.py`; `docs/APP_UPDATES.md` | Native helper waits for quit, swaps atomically, journals, recovers, rolls back a version that does not open and keeps one previous version. Remaining: /Applications and App Management permission on a real installation, and user acceptance. The fallback has no connected installer | R05, Q09 |
| R07 In Progress | Controlled hosted release builds only approved exact qualified commit/version; checksums/notes/source/notices; protected explicit approval before publish | `release_signing.py`, `scripts/native_release.py`, `swift/VERSION`, `native-release-candidate.yml`, `test_native_release.py`; `docs/RELEASE_PROCESS.md` | Tag-only hosted candidate, offline signing with readiness checks, signed updates and a rehearsal with a throwaway key. Remaining, all for the owner: application licence, source offer, creating the key, first tag (the hosted workflow has never run), Developer ID or accepting unnotarised, and approval to publish | R03, R04, R08; release approval |
| R08 Not Started | New nontechnical user downloads qualified app, discovers tools/auth, data/settings/cookies/history survive update/rollback | Existing app and private runtime/data separation | Fresh-user packaged end-to-end test, install destination/filesystem resolution, rollback failure/crash tests and explicit user account/media QA | RB01, V02, F01, R06 |

## Measured architecture-debt register

These are inspection evidence, not yet crash root causes. Each remediation must
carry regression tests and before/after measurements rather than a speculative
whole-app rewrite.

| Debt | Evidence on 2026-10-30 | Remediation / proof required |
| --- | --- | --- |
| UI concentration | `ui.py` 2,169 lines; settings762; queue presentation/formatting/model plus batch/cleanup responsibilities extracted, orchestration still concentrated | Preserve behavior/DB compatibility; measure coupling, not only moved lines |
| Per-row queue objects: removed | QTableView/model/native proxy and style-painted progress; no per-row Qt item/widget ownership; incremental append/remove, rare reset with UUID restoration | Paired100–5,000 RSS/widget/latency evidence in QUEUE_SCALE. History/analysed playlist still item-based; no global memory/leak guarantee |
| Full queue/history work: partial | Targeted queue progress; full history consumed0.530/0.537s in two callbacks/10000decoded jobs/70000cells. History projection guard in progress | Verify zero unchanged-history queries/cell replacements with immutable/filter/failure regressions and paired metrics. Metadata refresh/model migration still open |
| Selection/details minor: narrowed | Selection checkpoint reconciles surviving inline details; open dialog caption may still name A while body follows B, or say removed when merely filtered | Deferred caption/no-visible wording follow-up; not an action-ID mix-up |
| Theme propagation: local repair under verification | Stale QSS palette roles, native arrow and fixed status colors reproduced; actual System captions/disabled colors also failed contrast | `UI_CORRECTNESS.md`; consumer pixels/native source captures, full final tests and whole-A hosted acceptance still required |
| Per-job persistence: admission/status/removal/restart batched | Atomic iterable transactions; media admission saves before UI publication, status/removal use32-ID slices, restart has durable prepare/final commits per slice | Rollback/phantom/partial cleanup regressions pass. Small status actions still per-job; collection/relaunch, fault recovery and GUI enqueue latency remain |
| Modal batch loop: narrow fix verified | Previously one prompt per selected job; now one ID snapshot/one native keep-default dialog,800-job tests pass | Retain broader bounded asynchronous cancellation, per-item failure aggregation, collection controls and realistic worker/file-race qualification |
| Task admission | `TaskManager.start` creates a QThread per admitted task; callers own bounds | Measure actual concurrency/admission/callback queues; scheduler/backpressure tests, no per-queued-job thread explosion |
| Reported UI freeze; other faults unproven | User clarifies window stayed open. Initial baseline measured15s stalls at800/24s at1000; header/model fixes now pass frozen two-cycle matrix | Further remove measured history/playlist GUI work, profile retention/long gaps and reproduce live conditions only with explicit user participation; no invented native-crash cause |

## Next checkpoints and reporting contract

1. Baseline, scheduler, sibling restart, hidden History, one-shot ownership and
   console fixes through8d799de pass exact hosted gates. Wider P0 remains open;
   the successful frozen run still records multi-second collection delays.
2. Continue P0 history/playlist progress, persistence recovery/retention, duplicate/
   archive policy, queued edits and the reported window-stayed-open freeze.
   Repeated restart now uses validated fresh siblings locally; retain all ownership
   and legacy-folder restrictions. Visible History and long-lived retention still
   need measurements; do not treat hidden-query elimination as the whole fix.
3. Design system/research/mockups and **approved** professional native screens;
   real visual QA before claiming polish.
4. Real downloaded-media viewer/playback (separate from Inspect Video/preview).
5. Site-scoped auth/privacy/first run and broader source qualification.
6. Finish controlled component/application update, recovery and release gates.

After every checkpoint update this file with actual commits, exact CI evidence,
test/benchmark results, screenshot paths (currently **none for the new redesign**),
verified vs unverified behavior and next priority. Never remove unfinished rows
merely because a nearby feature or test exists. Explicit user live-validation,
licence, destination and release-approval dependencies remain visible.
