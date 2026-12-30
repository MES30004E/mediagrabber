# Review the real native preview

Use a trusted, already-built debug `MediaGrabber.app` staged by a supported
macOS build. This check does not build, sign, install, move, or upload the app.
The source revision metadata is a provenance cross-check, not a substitute for
obtaining the bundle from a trusted build. Do not use an unknown download or
your installed daily-use application.

From the project root, choose a new output directory under the already-ignored
`.tools` directory. Supply the full commit SHA of the build explicitly:

```sh
.venv/bin/python -B scripts/check_native_window.py \
  '/absolute/path/to/MediaGrabber.app' \
  --expected-revision FULL_BUILD_COMMIT_SHA \
  --review-output .tools/native-review-for-this-build
```

The preview uses its own AppKit window capture. It does not take a desktop
screenshot, require Accessibility permission, sign into a site, or use the
normal application catalog, queue or browser profile. The launcher supplies a
disposable home, state and temporary directory and does not pass inherited
credentials or development-worker overrides. The media-enabled preview uses
generated loopback transfers, including a two-item batch; it does not fetch
outside media.

If a run passes, the private directory contains 18 analysis-only or 30
media-enabled PNGs and `review.json` with the running revision, packaging type
and SHA-256 of each retained frame. A failed app launch or capture validation
does not export a review. The manifest always says human review is incomplete;
rendering and geometric checks alone do not count as acceptance.

Open the full-size PNGs before recording findings:

- At 720×520, read all primary actions, labels and overflow controls; flag
  clipping, overlapping controls, missing selection outlines and blocked scrolling.
- At 900×650 and 1180×820, compare light and dark for contrast, hierarchy, sidebar
  selection and table density. Check Review, History, Library playback and Convert
  when the media-enabled bundle supplies it.
- Separately test keyboard navigation, resizing while work is active and native
  fullscreen. Record each result with the exact revision, workspace, size/theme,
  and whether it was a screenshot inspection or a manual interaction. These
  interactions are not exercised by PNG capture alone.
- In a disposable Library, Command-click to select multiple rows on one page.
  In Library Actions, open **Remove Selected from Library…** and check the count.
  Cancel once (catalog unchanged), then confirm and verify just those references
  disappear after relaunch. Check that files and download History are unchanged
  and that changing pages does not carry hidden selections into the action.
- In a multi-page Download review, keep rows selected on different pages, then
  open Download Options and edit several selected rows on one page. Check the
  sheet's count, Cancel, Apply, and Use Batch Defaults; confirm the other page
  retains its prior options. Repeat with a filter and inspect the transfer
  confirmation's override count without starting a transfer.
- In a single-item options sheet, use a fixture with reported duration and
  distinct normal/automatic subtitle languages. Switch caption sources and
  verify the menu follows the source, a choice fills only the language field,
  and Cancel leaves the prior override unchanged. With a flat fixture that
  reports no languages, confirm the sheet still accepts a manual code and
  does not claim that subtitles are unavailable.
- In the same sheet choose **Check Formats and Languages** on a synthetic
  worker that advertises inspection. Check the summary, then close the sheet
  during a second check and open another item. The old result must not appear.
- With a synthetic item reporting two audio languages, require one, apply it,
  and check the choice in the single-item confirmation. Reopen its options and
  restore Automatic Audio. Other selected rows and saved defaults must not
  inherit the requirement.
- Inspect an item with separate video/audio streams and a combined stream.
  Check that choosing the combined stream hides the separate audio choices,
  that audio-only output clears any selected video stream, and that the exact
  choice appears in confirmation without changing the batch defaults.
- In a disposable preview profile, open Settings with ⌘,. Switch between
  System, Light and Dark and check both Settings and the main window. Relaunch
  to verify the saved choice, then select System and check that it follows
  macOS again. The automated capture changes only the running preview’s
  appearance and does not exercise the Settings picker or persistence.
- In the same disposable profile, save a temporary default download folder.
  After relaunch, confirm the Download menu still offers that folder and a
  one-off alternative. Cancel the transfer confirmation: no attempt folder
  should appear. Then rename the saved folder, create an empty replacement
  at its old path, and verify the default is refused without writing there.
- Open **Settings → Setup** and run the media worker check. Confirm that
  Download Readiness shows the same result, that the two views cannot
  launch simultaneous checks, and that the copied summary contains no
  file paths, account details or links. Repeat while a review is active:
  the check should be disabled until the review ends.
  Compare the displayed yt-dlp package version with the preview's build
  inputs. The label must not say that yt-dlp is up to date or site-tested.
- Review Batch Items and the Clear Completed confirmation on a disposable
  batch. The `batch-*` captures show the real two-item loopback batch before
  clearing. Check whether the table, outcomes and Clear Completed action are
  visible and easy to reach, especially in the compact window. The automated
  run exercises the mounted clear handlers and checks file preservation, but
  does not capture or click the confirmation dialog.
- On a disposable batch, switch Batch Items to Waiting, In Progress and
  Unfinished as rows change state. Check the count and the empty filter state.
  Page-scoped actions must not touch hidden rows; confirm that Clear Completed
  still describes its whole-batch scope even from a different filter.
- In History, use Batch Scope to choose Last Batch, Previous Batch, or an older
  saved batch after a disposable failure. Generate more than 20 receipts to
  check Newer/Older Batch Choices, then reopen the app and choose an old one.
  Verify that **Review Unfinished Items** counts only that receipt, reports
  omitted links, protects any existing Download draft, and
  doesn’t run analysis until requested. Refresh or change scopes while
  preparing the review and confirm stale results are discarded.
- Quit during a disposable batch with items still waiting, then reopen the app.
  **Review Unfinished Items** should include the items that never started, and
  nothing should download until a new review is confirmed.
- For a disposable native attempt with a stable media ID, remove its fixture
  output while the destination is still readable. **Check Files** should
  show it as missing and offer **Review Missing Download**. Check that the
  link is only staged, not downloaded. An unavailable volume or an unverified
  file must not expose this action.
- On Download, paste synthetic text with the Paste button and cancel a
  replacement of an existing draft. Drag an HTTP(S) browser address to the
  separate drop target and check that the draft is staged, not submitted.
  Check keyboard focus, compact layout, and that dragging a Finder file does
  not import it. No live download is needed.

Hosted validation still runs the existing ephemeral mode with no image upload.
There is no locally available native bundle for the current development tip, so
no new visual review has been recorded. Keep review output out of commits.
