# MediaGrabber native migration delivery

Shipping target: native Swift macOS app. Development: `codex/native-mediagrabber`
from `4bdd018efcf9c93ee98fb07d1ae80e21afef4342`, already containing the
`b603921` Phase 2 bridge. Keep the reliability branch usable without migrating
its user state. No simultaneous writers; no replay of mutations on reconnect.

## Architecture decision

Use SwiftUI for navigation, forms, workspace stages and appearance. Start with
the system table. Use AppKit for targeted gaps (measured large-table load,
window integration or a native player), not a duplicate frontend.
[NSViewRepresentable](https://developer.apple.com/documentation/swiftui/nsviewrepresentable)
provides the view lifecycle and coordinator for AppKit integration.
An all-AppKit app offers direct control but adds presentation/lifecycle work
across every screen; all-SwiftUI is simpler but should not commit us to a table
that fails the 5,000-row gates. Keep the current macOS 12 package baseline
unless a deployment-target change is justified and documented.

Reuse the Foundation bridge and Python extraction, ffmpeg processing and
torrent services. Move scheduling/ownership logic to a shared backend boundary
before exposing native download mutations; the Phase 2 worker is ephemeral,
not a replacement for queue persistence. Never treat protocol source UUIDs as
stable duplicate-prevention IDs.

## Active delivery and acceptance ledger

Cross-reference [feature backlog](FEATURE_BACKLOG.md) and [QA matrix](QA_MATRIX.md);
existing feature rows and evidence remain authoritative for the Python fallback.

The [native visual review guide](NATIVE_VISUAL_REVIEW.md) documents how to keep
revision-matched captures from a trusted prebuilt preview locally, without
publishing a bundle or using local Apple build tools.

| Priority / milestone | State and dependencies | Acceptance / evidence still required |
| --- | --- | --- |
| P0 native analysis + Direction A (U01/U05) | SwiftUI preview, scoped worker and signed synthetic workspace smoke exercised on hosted macOS. Local changes add sticky actions, populated Download captures and cancellable searches. | Requalify latest exact source and packaged builds. Review populated windows and exercise keyboard, resizing and live authenticated playlist flows. |
| P0 durable queue, history and ownership (Q/D rows) | Native journal, per-identity leases, sequential reviewed batches, interruption receipts and a paged per-item run list with display-only Clear Completed. The Python scheduler remains the fallback; receipts cannot replay or restart work. | Shared durable scheduler ownership, old DB fixtures, fault injection, durable scoped clear/restart, actual native 100/800/1000/5000 and long-run retention gates. Hosted and visual review of the new run list are pending. |
| P0 duplicate/archive (Q08) | Native review reads indexed candidates from the shared SQLite archive, checks file and volume evidence, offers Force and verified single-file relink, and rechecks eligible items before transfer. | Qualify real cross-volume failures, multi-file/large-file evidence and scale; preserve trusted identity reconciliation, no-overwrite and independent Library imports. |
| P1 branding (RB01) | Native staged bundle retains the original icon. The fallback spec emits `MediaGrabber.app` and new archives use MediaGrabber; readers accept historical assets and preserve the fallback bundle ID, original icon and storage/registration identifiers. | Verify exact hosted fallback bundle, About/menu and Dock/Finder. The existing local replacement destination remains unchanged until the storage decision. |
| P1 Library and playback (V rows) | Independent persistent imports, search/sort/filter, selected-file thumbnails, AVKit playback and track menus. Selected-file, playback-open and playback-failure storage checks run off the main actor; neither readability nor a thumbnail proves playability or identity. | Hosted storage-check regressions, actual populated visual/playback review, compatible format matrix, seek/fullscreen/track controls with real fixtures and recovery from a slow or disconnected drive. |
| P1 authentication + capabilities (AU/F/M rows) | Native Download supports per-review browser/export/Companion selection, guided registration, consent-bound capture and Disconnect; Python still owns extraction and secure storage. | Qualify the newly hosted registration/capture/Disconnect UI, live Incognito and Keychain, session verification and remaining multisite/network/subtitle/torrent parity. |
| P1 updates/package/distribution (R rows) | Existing Python artifact checks do not qualify Swift | Isolated signed archive, worker/resources/runtime verification, source and frozen launch, update rollback, visual review and release approval; exFAT destination unresolved. |

Hosted qualification checkpoints (development only):

- [Run 51953939400](https://github.com/MES30004E/mediagrabber/actions/runs/51953939400)
  on `9483d9e` passed Linux and packaged fallback, including the frozen Cocoa
  queue sizes and replacement, archive round trip and strict signature checks.
  The Swift job was cancelled without a runner or executed steps; the overall
  run was unsuccessful and did not qualify the native Library changes.
- [Run 51816605553](https://github.com/MES30004E/mediagrabber/actions/runs/51816605553)
  passed all three jobs at `fb39a3e`, including 1,398 Linux Python tests,
  10 Companion tests, and 146 Swift tests. The relocated signed preview
  exercised user-level registration and a pending capture lifecycle in a
  disposable home, as well as the mounted loopback Download and History
  path. The frozen probe does not sign in, submit cookies, or delete a
  Keychain item. Human visual review and live account acceptance remain open.
- [Run 51813275715](https://github.com/MES30004E/mediagrabber/actions/runs/51813275715)
  passed every job at `9e2bebbd48482ccf6bf528b11edd2d96abf31a9f`.
  Linux passed 1,388 Python and 10 Companion tests; Apple Silicon passed
  146 Swift and 141 backend Python tests. In the relocated signed app, the
  mounted Download workspace completed the generated loopback transfer;
  the output was playable, imported to Library, and represented in mounted
  History. The follow-up 200-of-240 Download page and all 24 captures passed
  the automated gate. The frozen worker ran bundled Node and read both solver
  assets. The packed Companion helper passed five framing cases, and the
  fallback passed its independent package job. This does not qualify live
  Chrome capture, the later registration UI, human visual review or release.
- [Run 50526207387](https://github.com/MES30004E/mediagrabber/actions/runs/50526207387)
  passed every job on `456c2e9bb9757be2e725230c0f728b9387e74b0d`:
  Python and Swift validation, both signed native preview variants, and the
  frozen Python fallback through its 5,000-item queue, replacement, archive
  round trip, and signature checks.
- [Run 50528326731](https://github.com/MES30004E/mediagrabber/actions/runs/50528326731)
  is the first run on `d93e6db0413554ef303f4bda06a25498d492dd10` with the
  real loopback download and verified History-to-Library requirement. Its
  Python and Swift jobs passed; inspect the packaged job separately for that
  new end-to-end evidence. A passing analysis-only preview does not prove it.
  The signed media-enabled check stopped at `downloadAnalysis`. Reproducing
  the frozen resource layout exposed a missing provider plugin: the worker
  discovers it when first loading the extractor, not during hello/ping.
  Both native worker builds now stage the pinned plugin under `provider_plugin`;
  the end-to-end check remains required on the next hosted run.
- [Run 50530074702](https://github.com/MES30004E/mediagrabber/actions/runs/50530074702)
  on `761eab3592022885cfb389b7dd35e58e9cb3a6a8` passed the Linux suite
  (1,330 Python and 10 Companion tests), macOS backend (110 tests), Cocoa
  fallback (300 tests), Swift build and all 141 Swift tests including worker
  interoperability, and the nine shared protocol fixtures. It stopped before
  launching the preview: PyInstaller resolved the plugin's relative
  `--add-data` source against the external spec directory. Both builds now
  use the absolute pinned checkout path; the local regression exercises
  PyInstaller's own resolver from a separate spec directory.
  The preview stager also copies the license from that pinned checkout. Hosted
  validation compares its bytes in the signed bundle and again after extracting
  the media-enabled preview archive. This is a development packaging check, not
  a substitute for the release source and notices review.
- [Run 50530845106](https://github.com/MES30004E/mediagrabber/actions/runs/50530845106)
  on `929a6c286bde5851dc556810353df97eeaa785ec` passed all three jobs:
  Linux (1,334
  Python and 10 Companion tests), macOS backend (110 tests), Cocoa
  regressions (300 tests), Swift build, all 141 Swift tests, and the nine
  protocol fixtures. The signed analysis-only preview built and ran with
  the pinned plugin, verified worker lifecycle, muted playback/seek and
  History-to-Library import, and passed all 18 own-window captures. The
  separate hosted `Verify signed native preview with packaged media tools`
  step also passed: its gate required the relocated bundle, frozen worker,
  real loopback download, playable output, verified History-to-Library import,
  conversion/track selection, and all 24 own-window captures. The packaged
  fallback passed 100/800/1,000/5,000-item queue checks plus replacement,
  archive round trip and signature verification. This is not human visual
  review, a live-site download test, or release qualification.

Playback direction: use AVFoundation and an
[AVPlayerView](https://developer.apple.com/documentation/avkit/avplayerview) for
native controls. Load [asset suitability and media selections](https://developer.apple.com/documentation/avfoundation/avasset)
asynchronously and verify with local fixture playback, not extensions or a
blanket codec promise. For unsupported combinations, qualify explicit conversion
to a new compatible copy or user-selected external playback; do not silently
modify or replace the library file.

## First checkpoint

The SwiftUI workspace accepts links/searches, shows busy/cancel/empty/review
states, and uses the real bridge for non-mutating preview. Each preview owns one
ephemeral worker. The request ID is chosen before sending so immediately
delivered events cannot race response-based registration. Accept the terminal
preview and acknowledgement before shutdown; explicit cancellation terminates
only this owned preview worker. No queue writes or credentials are introduced.

Hosted `swift build` and `swift test` are required, including the new
deterministic worker-preview test. Local Apple tools remain prohibited; source
changes alone are not build or visual evidence. Rollback is selecting the
unchanged Python fallback after closing the native worker. Don't publish or
install a release from this checkpoint.

In an authorized macOS development/test environment, the preview executable
requires absolute `MEDIAGRABBER_DEV_PYTHON`, `MEDIAGRABBER_DEV_ROOT` and
`MEDIAGRABBER_DEV_STATE` paths. Use a fresh test-state directory, not the installed
app's data directory. The final bundle must replace this development configuration
with verified worker/resource discovery.

## Rebrand inventory and compatibility boundary

- Native product/window: the executable, scene and development bundle are
  named MediaGrabber. The preview stager sets the display name and bundles
  the original icon; the analysis-only hosted job compares the icon bytes
  and signs and verifies that bundle. The media-enabled archive verifier now
  checks the final bundle name, display name, executable/icon references and
  original icon bytes before archiving and after extraction. The stricter
  gate passed on `9e2bebb` in run 51813275715. About/menu
  appearance and final installer identity still need qualification.
- Python fallback: visible application and Companion names were updated on
  `93352f7`. The fallback bundle filename and executable in the packaging
  workflow still have the old name. Keep those distinct from the support
  directory, Keychain service and native-messaging registration. A global
  rename would hide old data or break an existing browser connection.
- Distribution: `MorganMediaDownloader.spec`, `build_macos.sh`,
  `app_archives.py` and `app_updates.py` form a coupled archive/update boundary.
  Preserve old archive validation for existing clients; introduce the new bundle
  and archive identity through an explicitly tested, compatible transition.
- Companion: audit manifest display fields and popup/onboarding copy. Preserve
  the extension identity, native messaging registration and credential-store keys.
- Proof: scan the actual staged bundle and distributed archive as well as source;
  compare original icon bytes and load fixtures for legacy settings, history,
  auth-store identifiers and update staging. No old install is touched by this
  checkpoint.

## Current evidence

- Local backend subset: 60 passed; all nine protocol fixtures match.
- Reliability rollback point: GitHub Actions run 47805210007, attempt 2,
  succeeded on exact `4bdd018`. The packaged Python job emitted the four
  100/800/1000/5000 queue reports and replacement/source-unchanged evidence.
  This does not validate the new Swift frontend.
- First Swift preview commit `c462d67`, [run 50498793577](https://github.com/MES30004E/mediagrabber/actions/runs/50498793577):
  macOS Swift build and 29 tests passed (including four preview tests and real
  worker interoperability), 60 backend and 288 Cocoa fallback tests passed,
  and nine protocol fixtures matched. Linux: 1,160 Python and 10 JavaScript
  tests passed, with zero JavaScript skips. The packaging job is separate and
  does not qualify a native Swift bundle.
- Next commit adds a hosted debug launch gate: exercise the actual SwiftUI
  window, verify four own-content captures in Light and Dark at two requested
  sizes, and report actual geometry. No backend, personal data, screen-wide
  capture or image upload. Five portable verifier tests pass. This gate still
  requires hosted execution and is not itself a human visual review.

### Duplicate prevention foundation

The shared Python extractor now retains optional versioned YouTube video keys
from validated full and flat extraction results. Case-sensitive video IDs are
distinct, unsupported or conflicting extractor declarations remain unknown,
and existing saved jobs still decode without guessing an ID. This deliberately
does not change the Swift protocol, queue admission, filenames or cleanup.
The archive still needs final-extraction identity reconciliation and durable
artifact/volume verification before any automatic skip or relink is enabled.

`archive_policy.py` now classifies batches from supplied filesystem evidence:
verified copies skip by default; all-definitely-missing copies are eligible;
unavailable or uncertain copies hold; explicit Force never duplicates an
active job. Unknown identities are not collapsed. A 5,000-row regression
checks stable row order and one lookup per distinct inactive identity.
These are decision rules, not evidence that the filesystem was checked.
No UI or dispatcher consumes them yet.

The first archive persistence checkpoint adds an indexed, versioned candidate
table independent of queue rows. The completion API commits both records in one
transaction, handles repeated callbacks without resurrecting cleared jobs,
and rolls back both writes on error. These candidates are unverified. Scheduler
attempt fencing and file/volume evidence storage remain prerequisites for
connecting this API to automatic admission or Library.

Local full Python suite before the candidate-table change: 1,187 passed,
five existing Qt deprecation warnings. Candidate-table regressions run
separately; hosted results must be tied to the exact published commit.

The read-only probe accepts a volume-identity adapter and checks one absolute
path. It distinguishes confirmed absence from a volume mismatch, permission
failure, symlink, empty output and replacement during read. A verified unchanged
stat tuple can reuse its saved SHA-256 instead of re-reading the whole file.
This is not a GUI-callable service yet: the persistent volume adapter, evidence
writeback and owned timeout-bounded helper still need implementation.

Locate/Relink now has a read-only verifier for the explicitly selected path.
Only a digest match on the verified selected volume yields a successful
fingerprint; mismatches and legacy records without a digest do not. This is
not yet connected to a file picker or persistent relink transaction.

The full local regression suite including archive candidate persistence passed
1,194 tests (five existing Qt warnings). The isolated file-evidence and relink
changes were added afterward; the focused archive, identity and window-gate
suite passed 45 tests.

### Native playback slice

The Swift sidebar now separates Download and Library. Library can open an
explicitly chosen local media file, check AVFoundation playability, and present
`AVPlayerView` controls with fullscreen enabled. Unsupported/unavailable inputs
have a clear failure and a user-triggered default-player fallback. Leaving the
Library tears down this playback session. No catalog, thumbnail index, history
import or relink wiring is implied. The new local-audio fixture tests asset
loading, not rendered playback; hosted build, controls, alternate tracks and
actual video/audio playback still require verification.

Hosted run [50500800504](https://github.com/MES30004E/mediagrabber/actions/runs/50500800504)
on `9002498` built Swift and passed all 31 tests, including the generated
AVFoundation audio fixture. The native launch gate captured both Light frames
but failed with a combined geometry/appearance/capture assertion before producing
a Dark frame. The runner clamped the 1180×820 Light request to 1180×681. This is
not visual qualification. Follow-up separates failure categories and tests
debug-process appearance propagation without modifying system preferences.

[Run 50501325295](https://github.com/MES30004E/mediagrabber/actions/runs/50501325295)
on `7261f76` passed the hosted macOS job. The actual SwiftUI window produced
all four own-content captures: Light and Dark at 900×650, and both appearances
at 1180×681 (runner-clamped from 1180×820). The logs report Aqua and Dark Aqua
on the respective content views. Swift build and all 31 tests passed, as did
60 backend tests, 288 Cocoa fallback regressions and nine protocol fixtures.
This proves automated native launch and appearance capture, not human visual
review, fullscreen QA, or playback-control qualification. The smoke run does
not upload the images. Linux passed 1,205 Python and 10 JavaScript tests,
with zero JavaScript skips; fallback packaging has started separately.

Library now has a session catalog of explicitly imported local files, with
multi-file import, title search, type filtering, and title/recent sorting. The
catalog is kept when switching within a window; leaving Library stops playback.
Import does not scan storage or infer archive membership. New Swift tests cover
local-only references, repeated import, and stable selection IDs through search
and sort; these tests still require the next hosted run. A selected-file
Quick Look thumbnail requests only the selected, explicitly imported local file,
with no per-row tasks or disk cache. Host verification and visual review of the
thumbnail are pending. Durable catalog records and archive-managed locations
remain open.

Explicit imports now have a separate versioned native Library file with atomic
writes and one in-process store shared across windows. Missing media paths are
retained without probing them at startup. Unreadable documents are not replaced
and failed writes are not published as successful imports. Hosted debug smoke
uses an in-memory library and does not touch the user catalog. This file is
not the download archive: archive integration, cross-process ownership, and
bookmark-backed access for a future sandboxed build still need qualification.

### Disposable native preview bundle

The native branch's hosted window gate now stages `MediaGrabber.app` in a
fresh runner directory, with native bundle display metadata and a byte-for-byte
copy of the original `AppIcon.icns`. It checks the icon, ad-hoc signs and
verifies the disposable bundle, then launches its own executable for the
window check. The preview identifier is distinct from the installed fallback
and is not a production identity decision. No local codesign, install,
distribution or artifact upload is involved. The bundle does not yet ship the
Python worker or media tools; it is not a standalone download application.
Four local staging tests and five window-verifier tests passed. The bundled
native launch still needs hosted execution.

Playback also loads AVFoundation's audio and subtitle selection groups. Only
playable options from the open item are offered, with automatic selection and
Off where the group permits it. A stale menu cannot change a replacement item.
The generated PCM test checks that no subtitle menu is invented for plain audio;
multi-track media selection and actual playback remain hosted/manual QA work.

The next hosted native bundle gate also freezes a dedicated console Python
worker inside the temporary app. Swift locates only that executable next to
the app binary, with isolated state and no PATH-based executable discovery.
Source-mode Python paths are debug-only. The bundle smoke requires the actual
embedded worker to complete hello/ping/shutdown before testing captures; it
does not try a live download. Provider/media binaries, native durable queue,
and frozen extraction behavior are not qualified by this check.

On `b13fb4d`, [run 50503185250](https://github.com/MES30004E/mediagrabber/actions/runs/50503185250)
built the native Swift target. The catalog search/filter/order and worker locator
tests passed, but the first-launch catalog round trip failed. Hosted
`FileHandle(forReadingFrom:)` returned Cocoa code 4 (`fileNoSuchFile`), whereas
the loader only recognized `fileReadNoSuchFile`. The narrow fix accepts either
missing-file code without suppressing corrupt or inaccessible catalog errors.
The original round-trip regression is unchanged; a missing-parent test ensures
first launch does not create an empty file or directory. The bundle launch step
did not run on the failing commit.

The fix passed hosted macOS on exact `7ff2f52` in
[run 50503677843](https://github.com/MES30004E/mediagrabber/actions/runs/50503677843).
The Swift build and all 39 tests passed, including all five Library persistence
tests. The staged signed native bundle retained the original icon and started
its frozen worker for hello/ping/shutdown. All four own-window captures passed:
Light and Dark at 900×650 and at runner-clamped 1180×684. Backend 61, Cocoa
fallback 288 and all nine protocol fixtures passed. Linux passed 1,210 Python
and 10 JavaScript tests. This does not qualify
frozen download extraction, human visual review, playback controls, or
release distribution. Fallback packaging was still running at verification.

Native Download review now displays Spotify match scores as estimates and
leaves candidates unselected, including unscored Spotify rows. Mixed batches
still preselect ordinary media, and bulk selection never silently adds a
candidate. The new Swift regression covers a mixed batch and explicit
selection. This changes preview behavior only; native queue admission is not
yet connected.

PreviewService now has a scoped handoff for a reviewed result and the worker
session that owns its source IDs. The normal preview path still shuts down
immediately after returning the result. Future download admission can act
inside the owner scope, not by replaying IDs into a new worker. The real-worker
test checks the worker is still ready at the handoff and answers a ping;
shutdown is still required before the operation returns. No download mutation
is exposed from the UI by this change.

A single reviewed transfer now has a protocol-level integration slice. It
requires a selected source from the scoped preview, correlates completion with
the enqueue request, and waits for both acceptance and terminal success.
The fixture drives real Python JSONL, using a synthetic engine that creates
one file exclusively in a disposable destination. Python verifies the fixture
end to end; the Swift integration test still requires hosted execution. This
does not qualify live downloads, archive admission, durable scheduling,
destination reservation or native transfer controls.

The native transfer slice now requires an exclusive child directory under
an explicitly selected, existing parent. It refuses a reused attempt,
checks directory identity and emptiness before enqueue, and verifies that
reported outputs are nonempty regular files directly inside the reservation.
No cleanup authority is added. These checks do not guarantee resilience
against every mount change or concurrent external writer: persistent-volume
checks and overwrite protections at the engine boundary remain required before
enabling production native queue admission.

Reservation now creates the child relative to an already open parent descriptor
and verifies that the resulting filesystem identity is still reachable at the
expected path. This reduces the path-replacement window at creation; it does
not replace the checks needed when the download engine opens files later.

Worker-owned transfers now request yt-dlp no-overwrite behavior and protect
a distinct QuickTime remux target. The remux publishes a verified output
without replacing an existing entry, including one created during ffmpeg.
Filesystems without hardlinks fail that protected publication and retain the
original. Legacy Qt defaults and in-place remux of the job's own MP4 are
unchanged. This is narrower than complete filesystem ownership: subtitle
processing, resume and persistent-volume dispatch checks still need coverage.

[Hosted run 50505623642](https://github.com/MES30004E/mediagrabber/actions/runs/50505623642)
on exact `35c0727` passed the Swift build and all 46 tests, including explicit
Spotify match selection, the reviewed synthetic transfer through the real worker
and all five destination reservation/output checks. The signed preview bundle
passed frozen worker hello/ping/shutdown and four own-window captures in Light
and Dark (900×650 and runner-clamped 1180×684). All 62 backend tests, 288 Cocoa
fallback regressions and nine protocol fixtures passed. The prior fallback
package run 50503677843 passed on `7ff2f52` with two verified queue cycles each
at 100, 800, 1000 and 5000 items, plus replacement and archive verification.
Neither run qualifies production native download admission, live extraction
or visual review.

The reviewed-transfer slice now writes a separate process-owned attempt
journal before enqueue and commits completion only after checking the reported
files. A fresh owner reports unclosed attempts as interrupted without replay
or cleanup. The fixture checks completion survives reopening; a separate
recovery test checks partial files remain untouched. This is not yet a native
queue store: cross-process arbitration, archive integration, and a user-facing
recovery view remain open. Hosted Swift verification is pending.

The native sidebar now includes a read-only History view over that isolated
journal: readable states, output names, search, refresh and explicit empty/error
states. It does not scan outputs, replay attempts, delete records, or import
fallback history. The existing synthetic transfer path remains the only
producer covered so far; user-facing native download admission is still off.

Native attempt reservation now requires a writable local volume with a
persistent Foundation volume UUID. It checks that identity again before dispatch
and output acceptance, and keeps the UUID with the attempt journal. Unknown or
replaced storage is held even if a directory is still reachable at the same
path. Tests simulate absent and changed identities without mounting devices.
Physical external-drive behavior, cross-process ownership and worker-side
dispatch checks still need qualification.

The native enqueue options now carry the reserved directory's device and inode
as an optional pair (older protocol fixtures remain compatible). The worker
checks the exact directory before opening the engine and again before transfer,
the metadata-refresh retry, and local postprocessing. A missing protected
directory is not recreated, nor is a replacement used. Legacy clients that
omit identity keep their existing destination behavior. Local worker tests
cover both missing and replaced paths and verify the pair reaches the real
worker. This still is not a file-descriptor sandbox for every engine write.

Fault-injection tests now also replace the folder after metadata extraction and
at terminal output reporting. Transfer is blocked in the first case; in the
second the completion hook refuses to claim a file in the replacement folder.
The synthetic replacement is kept intact.

Additional fault-injection covers a swap during HTTP 403 metadata refresh and
while output verification runs. The worker does not retry in the replacement
and cannot report success after verification loses the reservation. Local
downloader, worker, compatibility and backend suites passed 52 tests.

[Run 50507505348](https://github.com/MES30004E/mediagrabber/actions/runs/50507505348)
on exact `8e3d7b0` passed hosted macOS: Swift build, 50 Swift tests, 69
backend tests, 288 Cocoa fallback tests and nine protocol fixtures. The tests
covered interrupted journal recovery without replay/deletion, search labels,
unknown/replaced volume identity, and the reviewed synthetic transfer with
persistent completion and destination identity. The signed native preview
passed embedded-worker lifecycle and four window captures at 900×650 and
runner-clamped 1180×684. The History view compiled; this run did not exercise
its interactions or provide human visual review. Hosted Linux was still
running at this checkpoint.

The native Download workspace now has an opt-in, debug-only single-item flow
(`MEDIAGRABBER_DEV_TRANSFERS=1` with an explicit `MEDIAGRABBER_DEV_STATE`).
It keeps the analysis worker open during review, requires exactly one deliberate
selection and a picked folder, then confirms the item and destination before
reservation and dispatch. Success and interruption refer to the isolated
History journal. No automatic retry/replay is offered. Production admission is
still disabled: this slice does not provide a persistent scheduler, archive
duplicate checks, live provider/media capabilities or qualified bulk downloads.

The opt-in transfer UI now receives correlated progress from the existing
worker stream. Unknown totals stay indeterminate, estimates are labelled,
and bytes/rate come from reported values. Same-stage updates are limited to
five per second; a stage change is shown promptly, and terminal completion
still depends on accepted and validated outputs. Swift presentation tests
and hosted interaction verification are pending.

The Stop Transfer path has a hosted regression fixture that emits progress only
after writing a synthetic partial. It cancels the scoped Swift operation,
expects no successful completion, then reopens the native journal and checks
both the interrupted status and the exact retained partial bytes. This models
interruption, not resumability or cooperative cancellation of every ffmpeg
child; hosted execution is still pending.

The fixture separately passed cooperative `jobs.cancel` through real Python
JSONL: the current job revision receives an accepted response, followed by a
correlated cancellation event with retained files. No final file is created,
the partial stays unchanged, and graceful shutdown succeeds. This confirms
the worker protocol seam; the Swift Stop Transfer control still uses owned
session cancellation as a fallback.

Stop Transfer now first uses the latest observed job/revision for the active
request, with stale revisions reported rather than silently replayed. The
UI waits for terminal cancellation and the worker drains through graceful
shutdown when it can. If the job has not been observed or the transport is
unavailable, it falls back to cancelling its owned session. The Swift fixture
now expects real cooperative acknowledgement plus retained partial output;
hosted execution of this updated test is pending.

[Run 50509765422](https://github.com/MES30004E/mediagrabber/actions/runs/50509765422)
on exact `9cf41aa` passed hosted macOS: Swift build, 55 Swift tests, 70 backend
tests, 288 Cocoa fallback tests and all nine protocol fixtures. In particular,
the synthetic reviewed transfer cooperatively stopped, preserved its partial
bytes, and reopened as Interrupted; consent and progress presentation checks
also passed. The signed bundle passed embedded worker startup/shutdown and
four own-window captures (900×650 and runner-clamped 1180×684). This does not
test the folder picker/confirmation clicks, real provider downloads or human
visual review. The same run's hosted Linux job passed 1,227 Python tests and
10 Companion JavaScript tests. Its fallback job also passed frozen Cocoa
queue probes at 100, 800, 1,000 and 5,000 items, replacement with the backup
retained, and a strict-signature archive round trip. The archive reported
publication not approved; these results apply to `9cf41aa`, not the later
native journal and branding changes.

Validated platform media keys now cross into native preview as an optional
field and are retained in the transfer journal. Old messages and records
without a key remain readable. For reserved native transfers, a known reviewed
key must match full extraction and any metadata-refresh retry; a divergent or
unproven key fails before transfer. No raw URL or arbitrary extractor value is
used as archive identity. This is not duplicate suppression yet: verified
artifact and storage evidence still has to drive admission.

The native journal now optionally retains a byte size and SHA-256 for each
owned final output of an identified transfer. Capture opens files read-only
relative to the reserved directory, rejects symlinks, and checks the file
identity and timestamps across the read. It attempts only batches of up to
16 files and 64 MiB, checking a cooperative two-second deadline between reads.
Larger, changing or otherwise uncheckable output can still finish normally
after destination validation, but never acquires duplicate-skip authority.
Existing journal files remain readable.

The opt-in single-item native review now checks up to four matching completed
locations before reserving a destination. A verified surviving file skips
by default and offers an explicit Force Re-download. A checked missing file
allows a new attempt; unavailable storage or uncertain evidence holds the
transfer. Force never bypasses an active attempt or a storage hold. This is
not a replacement for the indexed batch archive: shared fallback history,
large files without fingerprints and playlist admission still need work.
No production transfer gate has been opened.

Completed single-file attempts with recorded digests now offer **Locate
Existing File…** in History. The selected file's bytes and volume are checked
without writing to it, and the journal keeps the original attempt path and
adds the verified location. Duplicate admission rechecks both locations on
subsequent use. Failed verification keeps the previous link. Multi-file
attempts and records without a digest cannot yet be relinked.

Within one native process, review consent is validated before storage work.
The journal performs history admission, destination reservation and the
pending ownership write without yielding between them. Two windows
confirming the same known item cannot both create attempt folders; a second
confirmation is held even if it requested Force. This does not provide
native/fallback arbitration.

Native journals sharing the same local state now also use nonblocking
filesystem leases. A case-sensitive media key is claimed before reading
admission evidence; a separate attempt lease keeps a live pending record from
being displayed as interrupted by another app instance. Closing the lease
does not delete the output, journal record, or lock inode. Legacy journal
records remain readable. This does not arbitrate the Python fallback, prove
orphan worker shutdown, or provide a durable scheduler.
History relink uses the attempt lease and a direct record lookup instead of
scanning all records. A second writer cannot replace an older snapshot of the
same attempt while verification is underway.

For unavailable imported Library files, **Locate File…** now lets the user
select and confirm a new location. AVFoundation verifies playability before
the catalog can change, and a failed save keeps the prior entry. Imported
entries do not carry archive fingerprints, so the confirmation explicitly
disclaims identity verification. This Library action does not change
download History, duplicate admission, or any media file.
Library title ordering is now computed when references change and reused
while searching, filtering or selecting. Relinking updates the title order
without changing the item's position in the recently added view. This
removes repeated sorting from view redraws; large-Library interaction timing
is still unqualified.

Analysis preview now stores table rows and the default selection as worker
events arrive. Changing selection or updating progress no longer rebuilds the
entire row array. A synthetic 5,000-row state regression checks ordering and
that Select Non-Matches never silently selects Spotify candidates. This is
not a 5,000-row hosted UI benchmark or batch transfer qualification.
Native analysis review also searches title, uploader, source and collection.
The filtered table preserves selections outside the current search and shows
both the visible result count and total selection count. A hidden-only
selection cannot start a single-item transfer.
The native paste box now validates input when text changes instead of
splitting it on every redraw. An oversized pasted batch gets a concise
explanation rather than a generic worker error or silent truncation. The
service also checks the worker's advertised input count after handshake.
The per-request limit counts a playlist as one input; it is not a promise
that every large playlist can be held in a single worker session.
The worker now reports its result-capacity failure explicitly. On failure
or cancellation it releases the incomplete preview's source IDs without
invalidating other completed previews. The native UI does not present those
partial rows as ready or eligible for download.
The native receiver also enforces the worker's advertised row budget and a
local ceiling. Excess events cannot grow a partial preview indefinitely, and
an over-budget preview never becomes downloadable.

The fallback window, About menu, diagnostics, bundle display metadata and
Chrome Companion interface now use MediaGrabber branding. The current
fallback bundle filename, GUI executable, native-host registration, extension
key, Keychain services, and storage paths are unchanged. This is a display
rename, not an installer or compatibility migration. Hosted bundle checks
enforce the new display names and the existing extension identity.
Companion setup also displays the new name when generating its registration
and optional development launcher. Setup accepts the old owned registration
in place; the native host name, allowed extension origin, ownership marker,
and launcher path retain compatibility. Development release notes use the
new name without changing the archive schema or supported asset filenames.

The hosted native window smoke now captures Download, Library and History in
both appearances at both requested sizes. It checks that the captured
screens within each appearance differ, as well as requiring different Light
and Dark renders. Captures use disposable state and are not uploaded. This
adds rendering coverage for the empty workspaces; it does not replace human
visual review, populated Library QA or interaction testing.

[Run 50511951468](https://github.com/MES30004E/mediagrabber/actions/runs/50511951468)
on `93352f7` passed the macOS build, 64 Swift tests, 288 Cocoa tests, the
frozen worker lifecycle and 12 own-window captures. The wide request rendered
at 1180×684 on that runner; the smaller one rendered at 900×650. The next
smoke revision populates the isolated Library from a generated one-second
PCM file and requires AVFoundation to accept it before capturing. It still
does not prove transport controls, audio output, or human visual quality.
Linux passed 1,235 Python tests and 10 Companion tests on the same commit;
the fallback packaging job started and is not yet qualified on this tip.

Native History can filter attempt state independently from text search.
An explicit **Check Files** action probes only the selected completed attempt
and distinguishes verified files, missing files and unavailable storage.
It does not trigger a download, scan the volume, or change the attempt's
historical completion status. Reads use the same bounded evidence checks as
admission and are not run automatically for every row.

The signed preview smoke also seeds two real native journal entries under
its disposable state: one completed generated PCM file and one interrupted
attempt with a preserved partial. It checks the completed file and the
reopened journal before navigating to History. This does not touch the
installed app's state or exercise a real download. The generated PCM check
also starts muted AVPlayer playback, observes advancing media time, then
pauses and verifies a seek to a known timestamp. It does not qualify the
transport UI, audible output, or other media formats.

History now has an explicit **Add to Library** action for completed native
attempts. It rechecks the selected record, prefers a verified relink, and
adds only references to verified audio/video files, not sidecars. Unavailable,
missing or unverified files never flow into Library through this action.
No media data is copied and History remains an independent record of attempts.
The next signed-app smoke calls the same import action against its synthetic
completed attempt and checks the exact Library reference before capturing.
This tests the service path in the bundle, not sidebar clicks or button focus.

Library commits now reload the saved catalog under a nonblocking sidecar
lock before applying an import or relink. Cooperating native instances
preserve each other's imports and stale relinks fail instead of reverting
the latest location. The catalog schema is unchanged. Invalid files and
leaf symlinks are refused without overwriting them; no legacy writer or
cross-process live view refresh is implied.

History can now display readable records when another record is damaged or
unreadable. It reports the count and leaves the affected records untouched.
Duplicate admission still requires a complete journal snapshot, so an
unreadable record cannot silently authorize a new download.

Library playback now handles drive unmounts and rechecks the current file
when the player reports a failure. It clears the failed player item and
releases scoped access, retaining the catalog entry and offering Locate File
for unavailable media. It does not delete media or claim the file is gone.
Actual physical drive removal and reconnection still need manual validation.

Native completion now validates worker output names against the open reserved
directory descriptor. Only unique, canonical direct children that are
nonempty regular files on the expected device qualify. Alias paths, leaf
symlinks, embedded NULs and replaced directories are rejected without changing
any file. This fences completion; it does not grant cleanup authority.

Explicit History checks and Library imports now run storage reads outside
the journal actor. A slow device no longer holds up journal snapshots, and
only one explicit probe per journal runs at a time. A cancelled probe or a
record changed during the check cannot publish verified paths. This does not
remove the byte/time limit on fingerprints.
History exposes **Cancel Check** and cancels an unfinished explicit file
check when leaving the workspace. Cancelled checks do not update the status
message or add Library references. A kernel read already in progress must
return before the background check can finish unwinding.
Relink uses that same cancellable background probe slot, keeping its attempt
lease until verification and persistence finish. Cancellation leaves the
previous location unchanged; History snapshot reads do not have to wait
for the selected file to finish hashing.

Duplicate admission also uses the background storage probe slot. It holds
the media identity lease through verification and any reservation, and
discards the decision if the relevant completed records changed. A blocked
or cancelled check does not allocate a new output folder.
The Download workspace distinguishes that preflight from a running transfer:
**Cancel Check** ends the preparation, while **Stop Transfer** asks the
started worker to stop cooperatively. Cancellation copy no longer assumes
downloaded files or a History entry exist when preflight was cancelled.

Fallback dispatch now delegates its FIFO and independent media/torrent slot
policy to a UI-independent module. It avoids scanning waiting rows when all
slots are occupied. Settings, persistence and worker ownership are still
owned by the fallback UI; this extracts reusable policy, not a second
scheduler or native access to the fallback database.
The watchdog's job-state reconciliation also lives in this module, where
headless tests can assert the same behavior without importing Qt. The fallback
continues to own persistence, UI refresh and cancellation of its live workers.
Fallback dispatch now persists the staged running state before it publishes
active ownership or starts a worker. A rejected database write leaves the
waiting job unchanged and eligible for a later dispatch. This does not yet
make Qt and Swift share a persistent scheduler.
If worker startup is refused with no live owner, fallback dispatch restores
the waiting state. If that restore fails it shows Interrupted and does not
automatically retry. An existing or possibly started worker remains owned
until the usual terminal callback.
Worker updates now persist before publication. A failed terminal write is
not rendered as success; if the owner stops with only an active state saved,
the fallback records an interrupted attempt instead of retrying automatically.
Database reopen and live worker settlement now use the same interruption
rule: retain saved progress, clear stale extractor/transfer flags, and leave
queued and terminal jobs unchanged. Reopening projects the state in memory
without rewriting the persisted history.
The fallback task manager also checks the originating thread as well as the
logical task ID. Delayed progress, result and completion signals from a
previous worker cannot settle a replacement using the same ID.
The fallback now records archive candidates from its current owned terminal
result only. Full extraction and the returned transfer metadata must agree
with the reviewed stable identity; progress callbacks do not create
candidates. A candidate records a claimed location, not verified file or
volume evidence, and cannot suppress a download on its own.
The shared archive schema has an additive location-baseline table. A
completion-time probe can attach a volume ID and full-file fingerprint to the
exact recorded attempt. The first baseline is immutable; a delayed probe
cannot bind different bytes or a different attempt onto a saved record.
This does not backfill old candidates or enable admission. The production
volume/probe adapter is now wired in the fallback worker. It only attempts
bounded reads (64 MiB maximum and a cooperative four-second budget), obtains
the macOS mount UUID through a read-only query, and saves successful evidence
with the completion in the same SQLite transaction. Unavailable volume
services or files outside the budget leave the candidate unverified. Native
admission does not yet consume this shared archive.

The archive can now load candidate locations and their optional baselines
together by stable media ID in bounded SQL batches. A background batch
classifier applies the agreed policy using live file evidence. It checks at
most 32 locations within a cooperative deadline; unprobed candidates remain
unverified and cancellation returns no plan. The classifier is read-only and
does not enqueue by itself. The fallback hands reviewed selections to the
classifier in an owned worker, then shows one summary if anything was
previously downloaded, is already queued, or is held. Verified existing
files skip; confirmed missing files stay eligible; offline or unknown
evidence remains held. Missing-file retries reserve a fresh attempt folder
exclusively in their worker; an unexpected existing folder is never adopted.
The queue owner rechecks current queued identities
after the summary. The same dialog offers explicit **Force Re-download
Verified Copies**. Those copies use the exclusive fresh-destination path;
offline, uncertain and already-queued items remain held. Native playlist
admission and full-scale storage checks remain open.

The fallback archive now stores a verified relink separately from the original
completion. The background service reads only the explicitly chosen file and
records a replacement only when its size and full digest match the original
baseline. Subsequent batch review checks the replacement and, if necessary,
the original under the same probe budget. An unplugged linked volume remains
held unless another verified location exists. This service is not yet exposed
in the fallback UI. Native single-item review now also reads these fallback
archive rows through a read-only SQLite snapshot on the background probe slot.
It checks up to four indexed matching candidates, honors verified fallback
relinks, holds offline or ambiguous evidence, and re-reads the snapshot before
reserving a new destination. Old databases without archive tables are not
upgraded by the Swift reader. The native worker now publishes its owned,
identity-confirmed terminal primary-output candidate into the same archive on
explicit launch configuration. It records bounded file evidence when available
and does not write native job payloads or authentication data to fallback
History. Archive write failures do not invalidate the downloaded media.
Stable identity now covers the exact YouTube, Vimeo and Dailymotion video
extractors in both frontends. The namespace and case-sensitive ID travel in
the existing optional field and keep their existing database and lease format.
Neither generic results nor collection IDs are promoted to video identities.
Different Dailymotion ID forms are not assumed equivalent. The worker requires
the reviewed identity to match full extraction before it starts a transfer.
Synthetic Python tests cover payloads, transfer revalidation, archive writes
and lease contention; exact hosted Swift and live-site qualification are pending.
Python admission uses the same indexed recent-attempt window as native shared
archive review: four candidates per identity and a fifth-row overflow flag.
Once a candidate verifies, it stops searching that identity. If the visible
copies are missing and older rows were not checked, the result is Needs
Verification; confirmed unavailable storage still holds. Unchecked history is
not deleted or treated as missing. This bounds lookup work independently of
primary-output-only evidence. New multi-file attempts can persist a complete
manifest in the additive `archive_output_sets_v1` table (2–16 sibling files on
one volume, at most 64 MiB combined, bounded capture time). A verified set can
prevent a duplicate; a partial, changed or malformed set is unverified, all
files missing on the expected mounted volume is missing, and an unavailable
volume holds. No single-file baseline is created for these rows, so older
readers stay conservative and single-file relink is not offered. Native review
uses a linked archive output set only when every path, volume, size, and digest
agrees with the native journal; a legacy primary-only row cannot mask a missing
sidecar. This does not backfill old fallback
records. Hosted Swift verification remains pending.

Native Download offers **Check More Items** when a playlist exceeds one
archive-review probe budget. It keeps the selected rows, search and item
overrides intact, merges the new results into one summary, and only requests
archive evidence for unchecked identities. **Check Selected Downloads Again**
starts a fresh check after files or a drive have moved. These review results are
session-local; each eligible transfer still claims ownership and makes a fresh
admission decision. Pending items remain held if the user starts before all
checks finish. The Swift regression uses 33 existing items plus new, repeated,
and unknown-identity rows; hosted execution is pending.

Native History's **Locate Output Folder** action can relink a completed native
attempt with evidence for 2–16 sibling outputs. It verifies the exact recorded
names and digests under the selected folder, refuses leaf symlinks, and saves
only the folder and volume reference in the native journal. Original evidence
and media bytes remain untouched. A missing or changed member or a stale
selection cannot publish a relink. Subsequent file checks, Library import and
native duplicate review prefer the verified folder. For a shared-archive-only
download, Native History uses the same folder picker and stores the verified
folder and volume separately in `archive_output_relinks_v1`. Both readers
recheck the whole relocated set and fall back to the unchanged original
manifest. A native row with the same complete evidence uses that shared picker
and location rather than writing a second journal relink. Existing journal-only
relinks remain authoritative until explicitly migrated. The shared transaction
rejects stale selections; older readers ignore the additive table.
The Swift regression covers reopening, missing and
changed members, symlinks, stale selections and unavailable storage; it has
not yet run on hosted macOS.
Native reviewed admission and fallback dispatch now use the same nonblocking
per-identity lease next to the archive database. The fallback holds it through
owned worker settlement and rechecks file evidence before invoking the engine;
Force does not displace an active owner. Lock files contain no payload and stay
in place so competing processes do not lock different inodes. On native
transfer failure, cancellation, or timeout, the journal retains ownership until
the worker process exits; an ignored termination signal escalates through the
existing kill timer. A hosted regression fixture ignores SIGTERM and checks
process exit before the caller leaves its transfer scope. Abrupt parent death
and independently running subprocesses, packaged cross-app contention, unified
History and shared relink updates are not qualified by this check.

Native History now projects up to 500 recent shared archive candidates next
to native transfer attempts, without importing queue rows or decoding stored
job payloads. A native journal entry wins when it already lists that output.
Shared entries use the same explicit Check Files and Add to Library actions;
an exact row recheck fences out stale results, and only verified local URLs can
be added. Locate Existing File can update a shared archive entry in place when
the selected local file matches the original size and digest. The original
location is kept, and the write transaction rejects stale History selections.
Native History also projects completed legacy job metadata from the older
fallback schema, without querying payloads, URLs or file contents. A projected
legacy row is explicitly unverified and cannot suppress downloads or grant
Library import/relink authority. Shared and legacy projections have a combined
500-row display limit. New native records retain the correlated worker attempt
ID. When original evidence agrees, native History uses that shared relink for
display, verification and edits rather than storing a second mutable copy.
Older native records lack this link and continue using the local journal.
Older-history paging remains open.

The native download review now exposes a read-only archive summary for
multiple selected rows in development transfer mode. The SQLite lookup is
indexed, uses bounded parameter batches and caps locations per key. File
checks stop after 32 matching identities or an eight-second cooperative
budget, leaving unchecked candidates as needing verification. This does not
itself enqueue a batch or replace the transfer-time ownership check. After
one explicit destination confirmation, the development native UI can execute
eligible selected items serially in the reviewed worker session. Each item
claims and rechecks independently, reserves a fresh folder, and settles its
journal before the next item. Duplicate identities are grouped in preview
order; held items are summarized, and a transfer error stops the sequence.
Stopped batches keep the counts of completed, skipped and unfinished items and
leave completed files and interrupted attempts visible in History.
Stop Batch cancels the owning sequence even between items; single-item Stop
Transfer still uses the worker's cooperative cancellation path.
The confirmed plan is bound to the exact preview request and ordered source
selection. Dispatch cannot promote a held or skipped item from that plan;
fresh checks can only hold additional items that were eligible at confirmation.
Native reviewed transfers now expose collapsed Download Options for quality
and common video/audio outputs. The confirmed value applies to each eligible
item, while the existing worker owns format selection and the reserved folder.
The same panel can request one subtitle language and normal, automatic or
combined sourcing, with separate-file or embedded video output. Audio outputs
can request separate files but not embedding. Availability is determined by the
existing worker at transfer time. Native format and validated subtitle choices
are saved in a separate versioned preference key and can be reset. Destination,
URLs, cookies and worker state are not stored there. In a reviewed preview,
edit one item or apply a common override to selected items on the current page.
The editor counts its targets, can restore their use of batch defaults, and
rejects a changed review or target set. Off-page and filtered-out selections
keep their existing overrides. Overrides apply only to the confirmed source IDs
and are discarded on the next analysis; they are not yet durable queue settings.
Hosted Swift tests and mounted review of the counted editor are pending.

The single-item options sheet now shows duration when the completed analysis
reports it. When subtitles are enabled, it also offers up to 20 validated
language codes for the chosen source (normal, automatic, or both). Picking a
code updates only the current override draft; caption source and output settings
stay unchanged. Empty metadata means analysis did not report codes, not that
the media has no subtitles. Manual entry and the worker's transfer-time checks
remain available without another request. A separate **Check Formats and
Languages** action inspects just that item in the live reviewed worker if it
advertises the capability. It reuses the reviewed route and authentication,
rejects a mismatched verified media ID, and shows a bounded format, height and
audio-language summary plus refreshed subtitle codes. Closing the sheet discards
the result and requests cancellation; an extractor already in I/O may finish
before the worker releases the slot. If the worker supports a required audio
language, the sheet can apply one of the reported codes to that item alone.
Automatic Audio removes the requirement; it is never stored as a default.
The download resolves the language against fresh formats, including after its
one metadata refresh, and won’t substitute a different track. With a capable
worker, the sheet also offers exact video and audio-only stream IDs from
inspection. The worker revalidates unique playable IDs and stream compatibility
before transfer and after its metadata refresh. Exact choices are per-item,
are not saved as defaults, and do not claim a track is original. Hosted Swift
and visual checks remain.

Native analysis now exposes Direct, current system connection, and custom
unauthenticated HTTP/SOCKS5 routes. A reviewed transfer uses the same route
captured at analysis. The Python worker retains SOCKS hostname resolution
and connection behavior; no proxy credentials or endpoint values are stored
by this panel. It does not start or verify a VPN, control Tor, or reroute on failure.

Native analysis can explicitly use a selected signed-in browser for one reviewed
worker session. The reviewed transfer retains that choice; the next analysis is
public unless enabled again. Only the browser name and mode cross the protocol;
Swift does not access browser files or store authentication information. Native
Companion onboarding and real account validation remain open. Native review can
also select an existing cookie export for one worker session. The worker reads
at most 1 MiB into disposable memory streams so yt-dlp cannot rewrite the
user-selected export. No file path or cookie contents are saved by the native UI.
Terminal analysis and transfer errors retain the worker's safe authentication
category so native review can show recovery instructions instead of a generic
destination failure. No automatic sign-in or authentication retry is triggered.

The hosted signed-app window smoke also seeds a disposable legacy SQLite
download and checks that native History reads it as unverified before capturing
the window. It does not access personal History or an authenticated browser.

Library playback shows the duration returned by AVFoundation for the active
item and clears it when the player changes, closes or fails. A missing file
can be checked again after reconnecting its drive without changing the saved
reference or entering the relink flow.

The signed media-enabled window check is required to select an unavailable
Library entry, feed a synthetic Locate File result through the mounted
workspace's confirmation handler and reopen the disposable Library catalog.
It checks that only the reference changes: original fixture bytes, candidate
bytes and download History stay unchanged. This does not exercise the macOS
file picker or a physically disconnected drive. Hosted execution of this gate
is pending.

Hosted native preview packaging now has an additional gate using the same
verified FFmpeg and FFprobe build as the fallback. It stages only that pair
inside the frozen worker with its relocated dynamic libraries, retains the build manifest and notices, verifies
the signed app, and checks an offline synthetic PCM-to-AAC encode. This is a
packaging and codec check, not release qualification or live download testing.
The packaging gate also asks the frozen worker's actual resolver to locate
both packaged tools with system-only PATH, reporting booleans rather than paths.
This preview advertises macOS 15 when it includes media tools built for that target.
The native download screen also warns if worker startup finds either media tool
missing. This is a presence signal, not a claim that installed codecs or dylibs
are usable; that requires the separate frozen-worker qualification.
When the worker explicitly reports a missing tool, native review prevents
requested conversion/container output or embedded subtitles from reserving a
destination. Automatic output and workers without the new presence field retain
their existing behavior.

The development native shell includes a Convert workspace for an explicitly
selected local video. The bundled worker delegates to the existing conversion
engine's H.264 QuickTime, HEVC Smaller File, or MP4 stream-copy preset.
The workspace previews a portable, length-bounded name based on the selected
source. The worker independently rejects path separators, oversized names,
and non-MP4 output before converting. On macOS the worker publishes using
Darwin's exclusive rename relative to the verified destination directory,
without requiring hard links or falling back to a replacing rename.
It publishes a verified MP4 copy without overwriting
the original or an output that appears while it runs. The worker returns
safe categorical errors for an output collision, known
space or quota errors, or a changed destination. The UI offers a next step
without displaying private paths or raw diagnostics. This path requires the
bundled worker and media tools. The native workspace shows bounded, increasing
progress without exposing media paths or raw diagnostics; it only reports
completion after validating the published output. The source-engine tests
exercise all three presets with generated video, including rejecting
incompatible stream copy. The packaged-worker smoke check now also exercises
HEVC, successful remux, and rejected remux with the bundled tools and no
network or user media. The native Advanced Options disclosure offers a
1080p or 720p height cap without upscaling and a switch to omit subtitles.
Stream copy cannot resize, and the worker rejects that combination before
opening the source. Source-engine tests verify retained/omitted subtitles
and actual frame dimensions. Other advanced settings and hosted results remain open.
Stop Conversion closes the
owner pipe; the worker terminates and reaps an active encoder, removes its
partial output, and reports cancellation without changing the original. A
conversion already published before cancellation is reported as completed.
Input probing and output verification use bounded subprocesses and can delay
cancellation until the current check returns. Hosted packaging checks now
exercise the frozen worker's conversion command with a generated MPEG-4
fixture and verify that it leaves the original intact. That same hosted run
also exercises the native Swift conversion service inside the preview app,
checks that AVKit can play and seek in the resulting MP4, verifies selection
of its two alternate audio streams and embedded subtitle, checks the
selection state displayed by the track menus, adds it to Library
by reference, and captures the Convert workspace at compact, standard,
and large sizes in both appearances. The compact 720×520 request has
its own AppKit geometry bounds; larger screenshots cannot stand in for it.
Convert settings scroll independently, keeping Convert, Stop, and the
output actions visible when the window is short or Advanced Options is open.
Convert and Stop Conversion support the standard Return and Escape shortcuts
only while Convert is visible. Switching workspaces doesn’t cancel conversion.
Convert is available on normal launch when the bundle declares embedded or
adjacent media tools and resolves its native worker. It does not require the
experimental download opt-in. Analysis-only and source previews do not offer
the workspace. Hosted smoke uses this same capability check with isolated
state and requires a mounted Convert workspace only in the media-enabled
bundle; this does not enable normal-launch network transfers.
Download also separates the scrolling form from its action bar. Analyse,
Cancel/Stop, and the destination action don't scroll away; the preview
table retains a bounded viewport for large result sets.
Switching to another workspace preserves the Download review and active
transfer but releases its text focus and disables the hidden Analyse and
Stop keyboard actions. Keyboard behavior still needs interactive review.
Hosted Download captures seed 240 synthetic rows through ordinary analysis
events. The fixture has no live worker request or transfer authority, and
its populated review is separate from the real worker integration tests.
The hosted window must mount the bounded 200-row table for that fixture.
Hosted media captures prepare the synthetic input and expand Advanced
Options to exercise the populated form without starting a UI transfer.
In regular use, Add to Library is explicit and never moves or
copies the output. Library Actions can also prepare a selected local video
in Convert without starting a job or changing that video's reference.
The file pickers include known fallback containers such as MKV and WebM even
where macOS doesn't classify them as movies. If built-in playback fails for
a local video, the Library offers either the default external player or
explicit conversion. Selectability is not a guarantee of codec support.
The signed preview is archived and extracted to a fresh path containing spaces
before launch. The hosted check compares file contents and executable bits
and rechecks the signature before starting the extracted app. The temporary
archive is neither a release candidate nor uploaded. Its media probe requires the binaries inside the frozen worker's
extraction root, not adjacent tools or Homebrew executables.
The media-enabled smoke also serves one generated MP4 on an ephemeral
loopback port and runs normal analyse → reviewed transfer → History through
the signed preview and frozen worker. It checks retained source bytes,
actual playback even if metadata is remuxed, and verified import of the
downloaded output from History into Library. An unrecognized extractor can
produce verified local file evidence but still gains no duplicate identity.
No accounts, proxy, public site, or user data are used. This is not a
public-site, archive identity, or release qualification.
Download Readiness uses the same worker hello/ping/shutdown path as hosted
smoke. It sends no analysis request, URLs or authentication settings, and
distinguishes tool presence from actual codec or online access.
The Download workspace explicitly labels analysis-only builds, and the
readiness panel distinguishes missing FFmpeg from missing FFprobe without
enabling downloads for a preview-only configuration.
Copy Readiness Summary exposes only the validated build identity, protocol,
build mode, worker result,
and tool-presence flags. It does not read logs, include media URLs or paths,
or send a support report.
Native Download can select an existing local Tor listener explicitly.
The Python route uses SOCKS hostname resolution. The UI never starts Tor,
rotates circuits, or switches a failed proxy to Direct, and warns that
using a signed-in account can identify the user despite proxy routing.
The results show the worker-reported authentication category, so a one-review
sign-in remains visible after its input toggle resets. Unknown values display
generic text; no browser profile, account identity, or cookie path is shown.
Discard Review immediately clears the displayed results, pending confirmation,
and archive review before closing the scoped worker. It does not discard
downloaded files or History records.
The hosted gate independently requires each expected runtime result once,
as well as the capture matrix. It also requires the launched application to
report the same source revision as the hosted checkout. The capture checker decodes the full PNG,
rejects blank views, and compares rendered pixels rather than PNG metadata.
These checks do not replace visual review or qualify playback on their own.
The Library captures now open a synthetic media item through the same
workspace path as a normal selection, so both appearances include its
embedded player rather than an idle Library. The media-enabled run also
requires the audio and subtitle groups to reach that workspace.
This does not replace
manual interaction or qualify the converter for release.
History keeps small atomic receipts for the latest and previous batch counts,
so starting another batch does not immediately erase an interruption. If its
process exits before settlement, reopening shows the last saved counts as
interrupted. The receipt stores no source URLs or reusable worker identifiers
and never retries anything automatically. It can distinguish a manual stop,
sign-in requirement, transfer or recording failure, and app exit without a
final result. Older receipts still load without a recorded reason.
This is not a restartable queue;
native durable playlist dispatch and live storage/scale qualification remain open.
After checking a selected batch, the Download table shows the archive
classification beside each reviewed item, including verified existing,
previously downloaded but missing, and storage unavailable. The review
still checks each stable identity once, and those labels do not grant
permission to start a download before the normal per-item recheck.
The same review and confirmation summarize ready, skipped, and held items.
The review explains missing-file recovery and flags any ready item without a
duplicate identity instead of implying it has already been cleared.
When the bounded file-check budget runs out, the remaining checks are
marked deferred, not failed. **Check More Items** keeps the selection and
continues the review. Deferred rows remain held until checked. Receipts
retain the number deferred as a subset of held items, not a list to replay.
Choosing a destination also runs the archive check if the selection has not
been checked yet; the separate check remains available as a preview. A batch
with nothing eligible never opens the folder chooser on first check or
starts a regular transfer. The separate **Force Re-download Verified Copies**
action can include verified copies in one confirmation alongside new or missing
items. It never includes held, repeated, or deferred rows. Admission rechecks
selected copies, retains the identity lease, and reserves a new folder without
overwriting the existing file. The Swift worker regressions for force mode and
a copy changed since review still need hosted execution.
The 5,000-row synthetic regression checks that duplicate review probes each
distinct identity at most once and preserves the original order and eligibility.
The shared archive fixture also exercises the full-size indexed lookup. These
are not a timed real-drive or 5,000-download qualification: file verification
remains separately bounded and uncertain rows are held.
Transfer progress counts only eligible downloads; repeated, existing and held
selections still appear in the final summary and receipt, but they do not make
the in-progress count skip numbers. An item held by the last-minute archive
recheck reduces the remaining total. The live summary updates after each
saved outcome and clears the completed item's progress before checking the next.
An ordinary download failure does not abandon the rest of a reviewed batch
when the worker returns a terminal failure matching its accepted job and
attempt. The failed attempt is kept in History and counted in the receipt.
History can filter confirmed failures separately from interrupted attempts.
It records only a bounded failure category, not raw worker errors, and does
not admit partial files into the archive or Library. Older journal entries
without this category still open as before.
Authentication failures, cancellation, timeouts, and uncertain worker state
still stop the batch; no failed item is automatically retried.
The native transfer watchdog measures five minutes without reported forward
work, not overall download duration. Stage transitions and advancing bytes or
fragments renew the deadline; repeated identical progress does not. Stalled
workers are still reaped before releasing their ownership leases. This is not
resume support, and a backend that emits no progress during a long phase can
still time out.
An explicit History file check updates the row's displayed file status without
changing the saved successful attempt. A missing file points to Locate Existing
File, and unavailable storage offers Check Again after reconnection.
History search now debounces typing and filters the loaded snapshot off the
main actor. A newer query cancels obsolete work, and unrelated view changes
do not recompute the entire result list. This does not page the on-disk journal.
History also hides stale results and their file actions during a new search.
Refresh merges native and shared records and computes retry labels off the
UI thread. Leaving the workspace cancels a manual refresh so its results
cannot replace the next view’s state.
History renders up to 200 rows per page while search and status filters still
cover the entire loaded snapshot. Changing pages clears file actions for the
previous selection. This limits table rendering, not journal loading.
Refresh keeps the selected attempt by ID, including when newer rows move it to
another page. If it disappears, Refresh clears the selection and keeps the
nearest valid page. A new search or filter starts on the first page. The signed
preview gate exercises refresh against 205 additional disposable records in the
mounted workspace, then removes only those fixtures and verifies the original
rows return. Hosted execution is still pending.
Library and Download review also filter snapshots off the main actor. While a
new query is running, row actions cannot use old results. Download review still
preserves selections hidden by the current search, and Library lookup of the
selected row no longer scans the filtered catalog on each redraw. Synthetic
5,000-row regressions cover ordering, selection and cancellation; this does not
establish real-world playback, playlist extraction or long-running memory limits.
Manual Library batch import reports new references, already listed references,
and rejected selections without starting playback or scanning for missing files.
All Library writes (batch import, verified History import, converted copy,
relink, and reference removal) use the same off-thread reload, sort, and atomic
save. The cross-process lock and catalog format are unchanged. A save already
in progress can finish when the user switches workspaces; other windows receive
the saved catalog, but the old view won’t start playback or take over a newer
selection. Hosted verification of the Swift changes is pending.
Library playback stops on a matching unmount. If storage appears at the saved
location, Library prompts for an explicit Check Again; a mount notification
alone does not verify the file or resume playback.
Opening a Library file checks readability and resolves the mount off the UI
thread before AVFoundation prepares playback. After a player-item error, an
off-thread recheck distinguishes missing storage from an unplayable file.
Closing the player, changing files, or receiving a matching unmount invalidates
the pending recovery result. The hosted regression still needs to run; this
does not establish responsiveness under real external-drive timeouts.
Library renders at most 200 matching rows per page while searching and sorting
the entire catalog. Previous and Next affect only the table selection; media
already playing is not interrupted.
Library Actions can remove multiple references from the current page with one
confirmation. It never deletes media or changes download History. The catalog
save reloads under its existing lock and skips references that another writer
has already removed or relinked. Playback stops only if its current reference
was removed. Swift regressions cover page scope and concurrent catalog changes;
hosted execution and a mounted confirmation-dialog check are still pending.
Download shows how many selected items are outside the search, offers a
one-click way to keep only search matches, and includes the hidden count
in batch confirmation before any eligible item starts.
Download renders at most 200 results per page. Changing a row selection only
affects the current page; selections on other pages are retained and the batch
confirmation continues to represent the entire selection.
The This Page menu can select or clear a page at once. It never selects
unreviewed match candidates and does not change selections on other pages.
An explicit multi-line paste with too many items or too many UTF-8 bytes can
be split into bounded review groups without dropping or automatically
submitting any line. Overlong entries and hidden ASCII controls are refused.
Switching groups resets the preview and requires a new explicit Analyse.
This does not split the remote contents of one oversized playlist URL.
For a timed-out or over-capacity analysis involving multiple explicit inputs,
Download can split that group in two without replacing sibling groups or
submitting either one automatically. It never splits one remote playlist URL.
During analysis, Download shows an indeterminate indicator and a throttled
count as the worker reports items. Partial results are not selectable and
do not authorize a transfer. The count is not a playlist total or an ETA.
Each new result renews the three-minute analysis inactivity deadline. A slow
group can take longer when results keep arriving, but a stalled extractor is
still stopped and incomplete results are discarded.
The native worker now advertises and accepts the full 5,000-row preview budget
instead of stopping at 4,096. A 5,001st result fails the review and releases its
unpublished transfer selections. The retained job budget also allows the
5,000th sequential attempt; concurrent work remains capped at four. Synthetic
tests exercise both boundaries through the real Python service and JSONL
subprocess. The hosted Swift regression uses that same offline extractor
fixture to check ordering, pagination, selections and overflow across the
actual bridge. This is not a frozen-app 5,000-download run or evidence of
responsiveness and memory use with a live playlist.
[Run 50791725865](https://github.com/MES30004E/mediagrabber/actions/runs/50791725865)
built native Swift on `75fc4b9`, but the two new playlist tests did not
compile: their explicit inactivity timeout belongs to `withReviewedPreview`,
not `analyse`. The tests now call the existing scoped API with the same
timeout and assertions.
[Run 50792868084](https://github.com/MES30004E/mediagrabber/actions/runs/50792868084)
passed every job on `b888a9b281a0b63e4db58e7baf3b4af2145098d1`: 1,345
Linux Python tests, 10 Companion tests, 144 Swift tests and nine shared
protocol fixtures. The 5,000-row test preserved order and selection across
the Swift/Python pipe; the 5,001-row review remained non-transferable. The
signed analysis-only bundle hid Convert; the signed media-enabled bundle
mounted it without the download opt-in, passed conversion and track
selection, and repeated the loopback download-to-Library check. The
packaged fallback passed its queue, replacement and archive gates. These are
hosted synthetic checks; live playlist responsiveness and normal Finder
workflows still need qualification.
Before mapping a source's extractor results, the worker passes the remaining
session budget into the shared mapper. It stops at the first extra nonempty
entry and avoids further Spotify match searches once overflow is known. An
overflowing source publishes no partial rows, and the transfer-selection
guard still applies to the entire worker session. The fallback does not pass
this limit. This bounds application-side mapping, not the amount of data a
site extractor may fetch or assemble before returning.

The worker releases each transfer's mutable job and metadata after its
terminal event, across success, failure and cancellation. It keeps the
operation record for the session budget and shutdown joining, preserves
cached request acknowledgements, and ignores late progress and diagnostic
callbacks. Weak-reference tests show that the completed payloads are
collectible; that is not a long-running process memory benchmark.
[Run 50814254027](https://github.com/MES30004E/mediagrabber/actions/runs/50814254027)
on `86918fabd92a4b32eb9f3672edfd50afdc075d23` passed the hosted source
jobs: 1,348 Linux Python tests, 10 Companion tests, 122 macOS Python backend
tests, 300 Cocoa fallback tests, all 144 Swift tests, and nine shared
protocol fixtures. Both signed native preview variants passed, including the
relocated media-enabled bundle's loopback transfer, verified
History-to-Library import, and conversion check. The frozen fallback passed
the 100/800/1,000/5,000-item queue checks, replacement, archive round trip and
strict signature verification. The hosted capture checks do not constitute
human visual review.

Native batch review has a separate mixed-history regression at `eb0266b`:
one verified native copy should be skipped even if an older fallback copy
is on unavailable storage. [Focused hosted reproduction 50815729173](https://github.com/MES30004E/mediagrabber/actions/runs/50815729173)
uses a test-only workflow on `codex/native-archive-review-repro`. The
workflow is not part of the native development branch. Neither Apple
Silicon attempt received a runner or executed the test.
[Intel macOS run 51361961438](https://github.com/MES30004E/mediagrabber/actions/runs/51361961438)
ran the unchanged test and reproduced both assertions: it classified the
verified copy as held and reported one unavailable item instead of zero.
Batch review now stops once it verifies a native copy within the file-check
deadline, without probing an older fallback location. The
[isolated retest 51362683042](https://github.com/MES30004E/mediagrabber/actions/runs/51362683042)
at `82f0402` rebuilt on Intel macOS and passed the unchanged regression
(one test, zero failures). The native development checkout's implementation
and test matched the tested files byte for byte. Final qualification also
requires the normal Apple Silicon suite and packaged preview.

Local offscreen Python verification at `eb0266b` plus the branding checks,
with disposable state: 1,330 passed and 21 failed. The synthetic native Keychain round trip
reported a write failure; the failures in `test_queue_check.py`,
`test_queue_scale_probe.py` and `test_startup_check.py` hit the local
sandbox denial of `/bin/ps` for resident-memory sampling. The same 21 cases
failed before adding the branding checks. All 38 targeted preview-bundle and
capture-validator tests passed separately. Neither result exercises the
Swift duplicate regression.

[Run 50513980181](https://github.com/MES30004E/mediagrabber/actions/runs/50513980181)
on exact `d880446` passed hosted Swift build and all 81 Swift tests. The
signed preview exercised real muted PCM playback and seeking, synthetic
journal recovery and verified History-to-Library import. The populated
Library and History were included in the hosted capture sweep. This is not
manual interaction, real download, or release qualification.
Linux passed 1,238 Python tests and 10 Companion JavaScript tests on that
same commit; its fallback bundle job is still separate.

New native attempts retain the reviewed item's bounded, single-line title.
History shows and searches that title even when an attempt was interrupted
before a final filename was available. Old records fall back to the output
or attempt folder name; the journal does not add source URLs or credentials.
History labels the second and subsequent retained native attempts for a
stable platform ID. It does not group unrelated titles, hide unsuccessful
attempts, or infer retry counts for legacy records lacking stable identity.
**Review Again** now hands a canonical video link from an interrupted native
attempt to Download when the journal has a recognized YouTube, Vimeo, or
public-link Dailymotion video ID. The app does not persist the original link
or reconstruct private link parameters. A current draft requires explicit
replacement; an active review or transfer is never interrupted. The user
chooses authentication again and starts a fresh analysis, then confirms a
new transfer through the existing archive and ownership checks. This does
not resume partial files or replay a batch. Hosted Swift verification is
pending.

Native Download snapshots the selected folder off the UI thread before showing
confirmation. Both singles and batches check the resolved folder, volume UUID,
device and inode before creating each fresh attempt through its opened parent
directory. A replacement or different mounted volume stops the batch instead
of receiving later items; files from completed items are kept. The folder
snapshot is never persisted. Hosted filesystem and worker regressions are
pending, along with real external-drive testing.

Confirmed native batches show an in-memory **Batch Items** list in Download.
It displays the forwarded item result, distinguishes interrupted items from
those that never started, and renders up to 200 rows per page. **Clear
Completed** confirms one count and removes only the rows completed when that
confirmation opened. Files, the archive, and History are unaffected. The
list remains while navigating between workspaces in the same window and is
replaced on the next analysis. It is not a durable or restartable queue.
The signed media-enabled smoke now requires a two-item loopback batch. The
mounted table must show both completions and then show the cleared list; the
probe checks both outputs and History afterwards. It uses the same clear
handlers as the UI but does not simulate a click on the OS dialog. The Python
gate rejects missing, duplicate, or contradictory evidence. Hosted execution
and visual review of the Swift controls are still pending.

**Pause After Current Item** waits for the current item to finish and for its
receipt update to be saved, then blocks admission of the next item. **Resume
Batch** continues the same reviewed worker session and rechecks the next
item normally; **Stop Batch** also works while waiting. The pause is only
in memory and does not claim to suspend an active transfer or restore it
after app exit. Swift regressions cover cancellation at the pause boundary and
the real worker sequence; hosted execution is pending.

In **Batch Items**, **Cancel Selected Waiting Items** applies one confirmation
to the selected waiting rows on the current page. Dispatch and confirmation
share one main-actor check: any row already checking files or downloading is
left alone, and a cancelled row never reserves a folder or calls the worker.
Cancelled rows remain visible and contribute to the batch receipt once it
saves; older receipts still decode without this count. This is neither
removal of files nor cancellation of the active transfer. Swift model,
receipt and real-worker regressions still need hosted execution.

After a native batch ends, **Review Selected Unfinished Items** can stage a
fresh review of failed, interrupted, not-started, or cancelled rows selected
on the current page. It rebuilds known HTTPS video links from stable IDs,
keeps batch order, and reports omitted repeats and unsupported links before
replacing the Download draft. It does not save the original request,
reuse authentication, resume partial files, or auto-start analysis.
Items that require private link parameters still need the original input.
The original run remains visible until the next analysis. Hosted Swift
verification of this recovery path is pending.

History can filter to the last or previous saved batch, including after app
restart. Native attempts record the local receipt ID when reserving a
destination; the filter combines with the existing text and status filters.
Skipped, held, cancelled-before-start, and not-started items have no attempt
row. Older History rows remain readable in Full History and aren’t guessed
into a receipt. This does not save inputs or make a batch replayable. Swift
regression coverage exercises scoped History and reopened real-worker fixture
journals; hosted execution is pending.

**Cancel Waiting Items** accepts either the selected rows on the visible page
or every waiting row in the batch. One confirmation captures the target IDs.
Items that begin checking or downloading before confirmation are unaffected.
If no waiting items remain, the paused scheduler wakes only to save the final
counts and finish; it does not start another transfer. Cancelled rows remain
visible and no output or History records are removed. A 5,000-row model test
and paused-worker regression still need hosted Swift execution.

The media-enabled visual gate now waits for the mounted two-item batch and
its finished receipt, captures it at all three sizes in both appearances,
then exercises Clear Completed and checks both files and their receipt-linked
History rows. The Python gate rejects missing frames and frames that duplicate
the review screen. Media-enabled private review retains 30 images; the
analysis-only set stays at 18. No current-tip bundle or screenshots were
produced locally. Hosted execution and inspection of the actual frames are
still required.

Native **MediaGrabber → Settings** (⌘,) now exposes System, Light and Dark.
The [SwiftUI Settings scene](https://developer.apple.com/documentation/swiftui/settings)
provides the standard menu and shortcut. The app stores only the appearance
choice in its own preferences; it does not change macOS defaults or the
Python fallback’s settings. Missing or unrecognized choices follow macOS.
The [AppKit application appearance](https://developer.apple.com/documentation/appkit/nsapplication/appearance)
keeps SwiftUI and native controls under the same app-wide preference. The
packaged window smoke uses the same appearance setter without writing a
preference. Native Settings launch, live switching, persistence across
relaunch and human review remain to be qualified on macOS.

Settings can remember an explicitly chosen default download folder. Download
offers **Use Default Folder** and **Choose Another Folder**; both lead to the
existing confirmation. The preference stores the local resolved path, volume
UUID and directory inode; it is not a permission grant or a reserved output.
The saved folder is rechecked off the UI thread without creating anything.
An unavailable drive or changed identity does not trigger a fallback path.
The confirmation still binds each attempt to the checked folder. This does
not select an installation destination or alter the Python fallback. Swift
tests cover remapping and replacement; native picker, persistence and
removable-drive behavior still require hosted and manual qualification.

Native Settings now has a **Setup** tab with the existing offline worker
probe, build capability, separate FFmpeg/FFprobe results, and a redacted
support summary. Download and Settings share one probe and one result for
the launch. The probe cannot start during an owned review, and cancelling
does not let a review run until the probe worker has settled. The Setup
tab explains where to choose an authorized session; it never opens a site,
reads credentials, or claims to verify a session. The normal app still
needs hosted Swift qualification and a new-user review of both tabs.

Setup now reports the worker’s local yt-dlp package version and includes it
in the safe support summary. The Python worker reads local metadata without
initializing the provider or looking for updates; the Swift client validates
the label before displaying it. Older workers remain compatible and show
“not reported.” The packaged smoke requires the bundled worker to report a
valid version. This does not qualify the installed runtime for particular
sites, check the latest release, or activate an update.

Download now has a **Paste** action and a separate browser-link drop target.
Pasted lists and search terms go through bounded input validation and the
existing explicit grouping flow. A drop accepts one HTTP(S) link, not local
files or a URL containing user information. The app reads clipboard text only
when Paste is chosen; neither action starts analysis, a transfer, or an
authenticated session. Replacing an existing draft or staged group takes one
confirmation. Late drop results are discarded after edits, navigation, or
analysis, and an unresponsive provider is cancelled after five seconds.
Swift input tests and native browser/paste interaction still need macOS QA.

**Batch Items** can now show Waiting, In Progress, Completed, Unfinished,
or Held or Skipped across the live batch. Each filtered page keeps original
playlist order. Status changes update a positional index instead of
rebuilding thousands of rows; only the current page is rendered. Page
selection cannot act on rows that moved offscreen. Clear Completed and
Cancel All Waiting remain batch-wide and say so at confirmation. This does
not change transfer scheduling or what can be resumed after a restart.
Swift model coverage includes 5,000 items and finish/clear transitions;
hosted Swift execution and visual review of the picker are pending.

In History, Batch Scope offers the last and previous batches as well as older
saved summaries, in menus of up to 20 choices. As a new batch rotates the
latest and previous summaries, it preserves terminal outcomes by batch ID,
including the older previous summary from an existing installation. An
abandoned running batch is retained as interrupted after its lease is free.
Older summaries already rotated out by earlier builds cannot be reconstructed.
Unreadable saved summaries are reported separately from unreadable attempts.

A saved batch can offer **Review Unfinished Items** after the
batch stops running. The app
uses recorded attempts from that receipt, regardless of the current page
or text search. It rebuilds supported links in attempt order and reports
repeated or unavailable links. Pending and completed items aren’t recovered.

Each batch also saves a plan of its confirmed items before the first transfer,
so an interrupted batch can add the items it never attempted, including after
a crash. The plan holds validated content identities in review order, with no
URLs, titles, options or sign-in. It is removed when the batch finishes.
Items without a supported identity are counted as needing the original link.
Batches saved by earlier builds have no plan and recover attempts only.
Per-item options aren’t saved, so the fresh review starts from the defaults.

The links are staged only after the user accepts them in
Download, and replacing an existing draft still needs confirmation. No
credentials, original URLs or replay instructions are added to the journal.
Hosted Swift verification is pending, including the reopened worker fixture,
multi-batch rotation and older-scope interaction. Receipt choices are paged;
History still enumerates and reads saved summaries on refresh.

Cancelling the next item at a native pause boundary now wakes the scheduler
to skip that item and save its updated receipt count. The following eligible
item stays paused until Resume; nothing reserves a destination for the
cancelled row. Consecutive cancelled rows don’t rewrite identical receipts.
The three-item worker regression checks that only the first attempt exists
while paused and that the third starts only after explicit Resume. Hosted
Swift execution of that regression remains pending.

Duplicate admission and playlist review now use a scoped journal snapshot:
only matching completed records are retained and sorted. Invalid records,
including unrelated ones, are still counted, and admission still repeats the
scan after probing files. This avoids materializing the full History view
for each transfer, but journal reads remain linear in the number of saved
attempts. On-disk indexing and native scale measurements remain open. Swift
coverage checks case-sensitive matching, order, and failing closed if a
damaged record appears during a probe; hosted execution is pending.

After **Check Files** confirms a native History output is missing, **Review
Missing Download** can stage a supported canonical link in Download. This
keeps Locate available for a moved copy and does not offer re-review from
an unavailable drive or unverified result. Shared-only History entries
without a recorded media identity still need the original input. The
action never forces a re-download: it uses the existing draft confirmation
and the normal duplicate/storage checks before transfer. Hosted execution
of the missing-versus-unavailable regressions and UI is pending.
