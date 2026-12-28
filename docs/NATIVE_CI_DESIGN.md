# Native CI and validation limits

The active workflow is [Migration validation](../.github/workflows/migration-validation.yml).
It qualifies the Python fallback and the native Swift development build on
hosted runners; no local Apple toolchain, personal account, or installed app
is needed. Exact commit and run evidence lives in
[Native migration delivery](NATIVE_MIGRATION_DELIVERY.md).

## Jobs

1. Python: ubuntu-24.04, recursive submodule checkout, Python 3.12, distro-signed
   ffmpeg/ffprobe, wheels-only requirements, pip check and the full offscreen suite.
   Tests need binaries at resources/bin; symlinks use resolved installed Linux
   tools, never Mach-O assets. State is isolated under RUNNER_TEMP.
2. Swift: `macos-15`, recursive checkout, recorded Swift version, shared
   protocol fixtures, Python backend tests, and Cocoa fallback regressions.
   Requires `swift/Package.swift`, runs `swift build` and `swift test`, and
   runs XCTest against the real Python worker. On `codex/native-mediagrabber`
   this job also signs and launches the analysis-only SwiftUI preview.
3. Packaged runtime integration: starts only after both source jobs pass.
   Builds the pinned provider and verified media tools. On the native branch,
   it freezes the worker with the media tools, verifies the preview signature
   and resource bytes after archive extraction, and launches the extracted
   app. The fallback is also packaged and tested for queue handling at 100,
   800, 1,000 and 5,000 items, replacement, and archive/signature integrity.

SwiftPM builds the actual executable in `swift/`. The workflow stages its
`.app` metadata, original icon and worker using Python packaging scripts;
the preview does not rely on an Xcode project. The hosted runner records its
toolchain but does not qualify every supported OS/CPU combination. The
media-enabled preview is staged for macOS 15; the package's macOS 12 minimum
does not prove that bundle can run there.

## Trust and cache policy

Use checkout/setup-python actions pinned to full upstream commit SHAs. Only pip
download cache is reused, keyed by requirements/Python/OS through setup-python;
do not cache venvs, state, credentials, media, compiled Swift outputs or engine
binaries. No private cookies, signing secrets or notarisation are present.
Use pull_request rather than pull_request_target so untrusted code runs without
privileged repository context; token permissions are contents:read and checkout
credentials are not persisted. Private submodules would require a scoped binding,
but this provider submodule is public. No new PAT is assumed.

Requirements are ranges, not a reproducible lock. Baseline outputs remain a
dated result, and dependencies may vary in a future runner. Creating a lock and
trusted engine artifact manifest is separately planned release work; this design
does not invent hashes or disable package/TLS verification. Hosted Ubuntu apt
uses its configured signed repositories. Media tests prove required encoders
and local conversions; missing codecs must fail, not skip.

The workflow preserves test and build failure exit codes. No automatic artifact
upload can export histories/cookies. Add curated artifacts only after privacy
review of exact paths. Portable tests of a verifier do not prove that the native
window or frozen worker actually ran; check the hosted job's logs for the exact
commit.

## Read the packaging results separately

The analysis-only smoke checks the running bundle revision, worker lifecycle,
and own-window captures in three workspaces. A green Swift job does not prove
the separate media-enabled run. That run additionally requires a frozen worker
to download a generated loopback video, verify it through History and import it
into Library, and exercise local conversion, playback and track selection.
The media-enabled check also runs a two-item loopback batch. It observes both
completed rows in the mounted table, calls the mounted Clear Completed handlers,
then reopens History and verifies both files against their completion evidence.
It does not use Accessibility or click a system confirmation dialog.
Neither job uploads screenshots or qualifies live accounts, normal Finder
installation, human visual/accessibility review, signing with Developer ID,
or notarisation. Local Apple tools and the installation destination remain
outside these checks.


## Phase 2 workflow changes

migration/swift-bridge now triggers the workflow. The macos-15 job requires the
Swift package (no source-absence skip), installs Python 3.12 wheels, checks protocol
drift, runs Python backend tests, builds Swift and runs the entire XCTest suite
including exact shared fixtures and real Python worker interoperability. Integration
requires MORGAN_TEST_PYTHON; it cannot silently skip. No native app executable or UI
is required by the narrowed Phase 2 brief. The runner's Swift version is recorded;
exact toolchain pinning remains dependent on observed hosted qualification.
GitHub API access is necessary to inspect Actions results from Cloud. A Forbidden
API response must be reported as a verification blocker, not treated as CI success.
