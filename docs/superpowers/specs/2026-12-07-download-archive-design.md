# Download archive and safe duplicate prevention

Status: design record; partially implemented. See Q08 and
[`NATIVE_MIGRATION_DELIVERY.md`](../../NATIVE_MIGRATION_DELIVERY.md) for current
evidence and open scope. The integration facts below describe the original baseline.
Prepared 2026-12-07 against `8d799de1ff2567e2f76065e0e832fb3758fede40`.
Backlog: Q08, with Q01/Q09/Q11 safety and performance dependencies.

## Intent and agreed policy

Avoid wasting bandwidth without preventing recovery of missing downloads. The
user specified these rules; they are requirements, not implementation guesses:

| Evidence at batch check | Default action |
| --- | --- |
| Verified existing download | Skip; offer explicit Force Re-download |
| Previously downloaded, file genuinely missing | Label “Previously downloaded — file missing”; include in the new batch |
| Original storage disconnected or cannot be checked | Label “Storage unavailable”; hold, not automatic re-download |
| File moved | Let the user Locate/Relink a selected file, verify where possible, without copying or modifying it |
| New media | Include in the new batch |

Use stable platform/media identities, not titles or filenames. Apply the rules
automatically to thousands of entries with one batch summary, not per-entry
confirmation dialogs. Never unexpectedly overwrite files, erase history
automatically, or scan the computer for moved files. A successful new download
updates the verified location while preserving previous useful records.

## Approaches and decision

The two approaches presented were independent indexed archive tables in the
existing SQLite database, or a separate archive database. The user delegated
the choice to research. **Engineering choice: use the existing database.**

It permits one transaction to record job completion and its archive candidate,
uses the existing database lifecycle, and avoids cross-database reconciliation.
Archive records must be independent of queue rows: clearing/removing jobs must
not cascade into the archive. A separate database offers independent copying,
but that is not a requirement and adds failure coordination here.

yt-dlp's ID-only download archive is not the skip authority: it does not establish
that an output still exists or that its drive is available. Do not pass a global
historical archive to yt-dlp that could suppress the app's missing-file recovery.

## Current integration facts

- `models.py:MediaItem` lacks media ID. `downloader.py:_media_from_info` drops
  `info['id']`, and flat entries may supply `ie_key` instead of `extractor_key`.
- `MainWindow._enqueue_payload` creates new UUID jobs and commits the admission
  before publishing them to the runnable queue. Preserve that ordering.
- `Database` currently stores only jobs; History queries those same records.
- `download_job` sends a terminal progress value and returns a result. Both can
  reach `_job_changed`; completion recording must be idempotent.
- `formats.py:build_ydl_options` uses a readable title-based template, with no
  explicit archive or no-overwrite policy. Compatibility processing can replace
  a target. Archive identity must never grant deletion or replacement ownership.
- `ensure_output_directory` creates directories before extraction. Storage
  validation must precede this, or a missing external mount could be recreated
  as an ordinary local directory.

## Identity and coverage

Add optional, backward-compatible identity fields to MediaItem and preserve them
through analysis, flat entries, detailed inspection, worker snapshots, retries,
serialization and successful extraction. The canonical key is a versioned
extractor/platform namespace plus its exact, case-sensitive media ID. Normalize
only documented extractor aliases (for example YouTube variants); never titles.
Spotify metadata matches use the selected downloadable source identity, not a
Spotify track title or claim of direct Spotify media downloading.

For generic/ambiguous extractors, absent IDs or conflicting full-extraction IDs,
do not invent a stable key or merge records. Mark “Identity not verified” and
report that duplicate prevention is unavailable for that item. A known canonical
YouTube URL can supply its exact ID without network work, using a strict parser;
do not use arbitrary URL stems, tracking URLs or search strings as IDs.

This increment covers yt-dlp media, not torrent payload identity, arbitrary local
conversion, or Library playback. Preserve those existing paths unchanged. The
backend/Swift protocol contract stays unchanged unless a separately reviewed
additive contract is genuinely required; no Swift work is part of this feature.

Engineering default: duplicate identity is content-level, across formats. A
different quality/audio/container does not silently bypass an existing verified
download; the summary shows the saved variant and requested variant, and Force
creates the intentional additional copy. Within one ordinary batch, select the
first occurrence of an identity and count the remaining occurrences as repeats.
An identity already queued/running is shown separately and not queued again;
users resume/retry its existing job. Force for a completed archive does not
silently restart or duplicate an active job.

## Persistent model and transactions

Use additive versioned schema migrations and indexed tables for:

1. Media identity and descriptive metadata, with a unique namespace/media-ID key.
2. Download artifacts: persistent attempt ID, source job ID for provenance only,
   primary output/sidecar roles, requested and actual format summary, completion
   time, verification state, byte size and SHA-256 when established.
3. Locations: artifact reference, volume identity, root-relative and last known
   absolute path, file identity/stat evidence, verification time and current state.
   Retain superseded locations rather than deleting them on relink/re-download.

These tables have no cascading job foreign key. Exact table names and indexes
are builder decisions. Index identity lookups and artifact/location foreign keys;
never deserialize every job payload to answer an archive query.

An optional persistent attempt UUID is assigned before a new transfer and changes
only for a fresh attempt, not Resume. Completion upserts by attempt/artifact role,
so terminal progress plus result cannot create two historical downloads. Completed
and Completed-with-warnings qualify only with an actual primary final output;
failed/cancelled work and partial files do not become verified artifacts.

Persist the completed job and an unverified archive candidate atomically before
publishing completion. File verification happens outside the DB lock, then an
idempotent transaction records its evidence. Removing a completed queue row during
verification does not remove the candidate. Recheck version/attempt before
accepting a late result; stale completion must not overwrite a newer location.
Database failures roll back the whole logical write and remain visible; a file
on disk is not silently reported as archived when persistence failed.

## File verification and storage availability

After successful final postprocessing, read the primary file in bounded chunks
and compute SHA-256 once, off the GUI thread. Compare file identity/size/times
before and after hashing; changed-during-read evidence is invalid. A pending or
failed verification is visibly “Needs verification”, not verified or missing.

For repeated playlist checks, first verify the original volume, then use a fresh
regular-file/readability/stat check against saved file identity, size and times.
Unchanged metadata on the same verified volume permits the fast existing-file
decision. This is a practical duplicate check, not adversarial tamper detection.
Changed metadata requires a fresh hash against the stored digest before skipping.
Do not hash every large file every time a playlist is added.

Engineering default for a confirmed saved-file digest mismatch: label “File
changed — needs review”, hold it out of automatic admission and preserve both
the file and old evidence. It is neither verified existing nor definitely missing.
Offer Locate/Relink or explicit Force into a new attempt directory; never replace
the changed file. This resolves the independent builder review's only important
question and requires a regression test alongside relink mismatch tests.

Qt's mounted-volume/readiness data is useful but mount names and device paths
alone are not persistent volume identity. On macOS use the documented persistent
volume UUID (CoreFoundation/Foundation resource property), accessed without
Xcode, admin tools or shelling out to disk-management commands. Keep this behind
an injectable platform adapter and qualify it in the frozen app. On filesystems
without a reliable identity, do not guess: show storage/verification uncertainty.

Missing requires the correct original volume to be mounted and ready, the path
to be checked successfully, and a definite not-found result. Permission errors,
timeouts, wrong-volume-at-same-name, unready media and unavailable UUID evidence
are not proof of deletion. Never auto-mount drives or mkdir at a missing mount.
Recheck availability immediately before dispatch as well as during preflight.
If any verified accessible historical copy exists, it can satisfy the content
check. If all known copies are definitely missing, include re-download; if any
unchecked/unavailable copy remains and none is verified, hold conservatively.

Locate/Relink reads only the user-selected file. An exact stored digest match
creates a verified new location and preserves the old one. A mismatch is not
accepted as that artifact. Legacy artifacts without a digest may be associated
only as explicitly user-confirmed/unverified; do not claim hash proof of source
identity or silently auto-skip them. Users can instead choose a fresh download.
Relink never adds a path to a job's deletion/cleanup inventory.

## Batch flow and bounded work

Create one cancellable preflight operation from immutable selected-item/options
snapshots. Query IDs in bounded SQL chunks, enumerate mounted volumes once per
check snapshot, and publish summary updates in bounded batches. Do not create a
thread, dialog or network request per entry, or fetch authenticated metadata just
to deduplicate an already identified flat playlist.

File operations can hang on disconnected/network storage. Use an owned read-only
helper process for filesystem probing/hashing with bounded concurrency (one
helper initially), response size and request/idle deadlines. Cancellation or
shutdown terminates and reaps only that owned helper; it must not leave an
uninterruptible GUI-owned thread waiting on filesystem I/O. Reuse the app's
frozen/source entry dispatch approach, not the authenticated native-messaging
endpoint or Swift bridge protocol. The exact transport is a builder decision,
but source and frozen child-launch, malformed output, timeout, cancellation and
shutdown tests are mandatory. No helper gets cookies or makes network requests.

Present a single pre-download summary: Existing, Missing, Storage unavailable,
New, plus Already queued/Repeated and Needs verification where applicable. Include
counts, final number to queue, requested variant and explicit Force choices.
The user can start eligible items while held items remain unqueued; one summary
acceptance, never thousands of questions. Locate/Relink is user-initiated, not a
dialog automatically opened for each row. Visual layout follows native existing
components; full navigation redesign is outside this increment.

Before admission, revalidate queue membership/archive generation and any changed
storage evidence. Reserve identities for the current admission so double-clicks
or two concurrent checks cannot enqueue duplicates. A stale result triggers a
new summary, never silent use of old permissions. Cancel commits no new jobs.
Admission keeps the existing transaction-before-visible-queue invariant.

## No-overwrite and recovery boundaries

Engineering proposal: fresh media downloads use a readable, unique attempt
directory beneath the selected/organized destination; filename templates apply
inside it. Reserve the directory exclusively, reject template escapes/symlink
escapes, and explicitly prohibit unowned-file replacement in yt-dlp and local
postprocessing. Force Re-download makes another attempt directory, never deletion
authority. This is a deliberate folder-layout change for new jobs, not a move or
rename of existing files. Present the actual destination before admission.

Reuse the stable restart-parent contract in RESTART_DESTINATIONS.md: fresh
attempts are siblings, never repeatedly nested. Existing Resume retains only its
verified owned partial paths. Legacy jobs keep their paths; if safe ownership of
an existing target cannot be established, hold for review rather than overwrite.
Archive location and cleanup ownership remain separate throughout.

On restart, retry pending verification in bounded work; do not mark it missing.
Import surviving legacy completed jobs lazily and idempotently. Trust only exact
recoverable identities; unresolved records stay visible without false skip
claims. Queue records deleted before this feature cannot be reconstructed, and
the app must say so rather than scan the computer. No destructive schema migration
or automatic pruning of historical evidence is allowed.

## Scope, test gates and rollout

Affected existing modules: models, downloader, database, UI admission/completion,
formats, parsing/output validation, compatibility, task/entry-point integration,
and packaged-runtime checks. Prefer small new archive identity/policy/storage/
service modules rather than more business rules embedded in MainWindow. Exact
module partition, SQL names and transport implementation are left to the builder.

Tests must cover canonical cross-URL IDs and case-sensitive distinctions; flat
playlist/inspection preservation; format variants; unknown/legacy identities;
same-batch and concurrent admission; transaction faults; duplicate terminal
callbacks; clearing jobs while verification completes; crash/relaunch recovery;
existing/missing/disconnected/renamed/replaced/unreadable volumes; changed file
metadata/digests; relink mismatch and no modification/deletion authority; Force
isolation; template traversal and postprocessing collisions; storage disappearing
between summary and dispatch; helper failure/cancel/shutdown and stale results.

Exercise 100/800/1,000/5,000 entries with deterministic lookup/stat/hash/worker
counts, measured GUI delay and cancellation, not just a loose wall-time test.
Qualify native summary keyboard/filter/selection behavior and frozen helper launch.
Preserve all existing queue ownership, restart, auth and no-route-fallback tests.
Run full Python/JS/protocol checks and existing hosted macOS/Swift/package gates;
no skips, weakened assertions or private/live-account tests to manufacture green.

Implement in reviewed slices only after design approval. Rollback source point is
`8d799de1ff2567e2f76065e0e832fb3758fede40`, qualified by run42387405469 attempt1.
Rollback must retain new archive tables and files; old code ignores optional
fields, but downgrade/resume compatibility still needs explicit tests. No merge
to main, protected Swift edits, release, installation or provider repin.

## Research basis

- [SQLite transactions](https://www.sqlite.org/lang_transaction.html): shared
  transaction boundaries support the single-database choice; keep writes short.
- [Qt QStorageInfo](https://doc.qt.io/qtforpython-6/PySide6/QtCore/QStorageInfo.html):
  mounted-volume/readiness information; not evidence of a persistent macOS UUID.
- [Apple volume UUID](https://developer.apple.com/documentation/foundation/urlresourcevalues/volumeuuidstring)
  and [volume resource keys](https://developer.apple.com/documentation/corefoundation/volume-property-keys):
  persistent UUID may be unavailable, requiring a conservative fallback.
- [yt-dlp YoutubeDL archive implementation](https://github.com/yt-dlp/yt-dlp/blob/master/yt_dlp/YoutubeDL.py):
  extractor/ID membership is not a file or storage verification policy.

These sources informed the engineering choices; they do not prove implementation
or performance. Repository evidence and synthetic tests must establish those.
