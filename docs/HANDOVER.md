# Durable development handover

Updated 2026-11-07. Active programme: Full Product Completion Mission; scope and
approval limits in PRODUCT_SPEC/FEATURE_BACKLOG/RELEASE_READINESS.

- Branch: `improvement/download-reliability`.
- Last qualified source: `fc230cf870a78e40602fc3e9b7fbfb3d84b895f5`.
- Hosted run42385548457 attempt1: all jobs passed; strict actual frozen reports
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
6. B5/B6 are committed locally as4dd309b3ad3a21e9a45930fa20ed0dd568601197
   after history/provider/exact-index audit; not yet published. Torrent markers prune
   only after successful DB removal; full1,084passed156.41s. Live console filtering
   avoids100full scans/1million entries for100messages at10k-buffer occupancy.
   Thirteen UI RED regressions→65related/native65/independent50pass; final full
   1,133passed156.73s/no skips, exact hosted pending. Preceding fc230 package has
   passed, so publish after final audit and verify exact hosted tip. No whole
   progress-backlog/freeze claim.
7. NATIVE_WORKFLOW_RESEARCH.md contains preliminary official source evidence,
   not an approved redesign. Refero subscription unavailable; no subscription
   changes. Continue mission milestones; real design proposals precede major UI,
   actual playback precedes Viewer acceptance, live private QA needs the user.

Use project Python, isolated test data and the standalone Git if Apple's Git is
licence-gated. No local build/sign/admin tools. Security gates before every push;
same exact-source hosted checks after a meaningful implementation checkpoint,
not repeated rebuilding of unchanged successful artefacts.
