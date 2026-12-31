# Release readiness

Updated 2026-12-23. **Not ready for stable public release.** No release, uploaded
asset, user installation or notarisation is implied by CI success.

## Native Swift development evidence

The native SwiftUI frontend is the product target. Python/PySide6 remains
the validated fallback, and the native app retains the isolated Python
worker for extraction and conversion.

- [Run 50814254027](https://github.com/MES30004E/mediagrabber/actions/runs/50814254027)
  passed all jobs on exact `86918fabd92a4b32eb9f3672edfd50afdc075d23`.
  The relocated media-enabled preview passed the loopback download, verified
  History-to-Library import, playback, and conversion with alternate audio and
  captions. Its 24 capture checks covered Download, Library, History and
  Convert under Light and Dark, including 720×520; the requested 1180×820
  windows rendered at 1180×684. The captures were checked inside CI, not
  published or visually reviewed. The frozen fallback passed all four queue
  sizes, replacement, archive round trip and signature checks. The worker
  tests check collection of completed job payloads, not long-run app memory.
- [Run 50792868084](https://github.com/MES30004E/mediagrabber/actions/runs/50792868084)
  passed all jobs on exact `b888a9b281a0b63e4db58e7baf3b4af2145098d1`.
  The Swift suite passed all 144 tests, including the 5,000-row worker bridge
  review and rejection of a 5,001-row overflow. The signed media-enabled
  bundle mounted Convert in hosted smoke without the experimental download
  opt-in. Normal Finder launch was not tested. The isolated loopback and
  frozen fallback checks also passed. This does not qualify native queue
  durability or a live site.
- [Run 50530845106](https://github.com/MES30004E/mediagrabber/actions/runs/50530845106)
  passed all jobs on exact `929a6c286bde5851dc556810353df97eeaa785ec`.
  The ad-hoc-signed, archive-extracted media-enabled app used its frozen
  worker to download a generated loopback video. The app verified and played
  the output and added it to Library through History without copying it.
  Local conversion, alternate audio and caption selection, and 24 automated
  captures also passed. The fallback passed its four queue sizes, isolated
  replacement, archive round trip, and signature checks. This does not
  validate live sites, human visual review, or a production release.
- [Run 50522219189](https://github.com/MES30004E/mediagrabber/actions/runs/50522219189)
  on exact `cb549661809025cf4805ebcaee9c80eeaeb1d418` passed Linux (1,306
  Python tests and 10 Companion tests) and hosted macOS source/preview
  checks (Swift 6.1.2, 104 Swift tests, 102 relevant Python backend tests,
  nine protocol fixtures). The signed preview logs verify worker lifecycle,
  muted PCM playback and seek, synthetic History recovery and import into
  Library, and twelve window captures across Download, Library, and History.
  The large capture request was clamped to 1180×684; that is not evidence
  of an actual 1180×820 viewport. The separate signed native preview step
  with bundled media tools also passed: frozen-worker QuickTime, HEVC,
  remux and rejected remux; native QuickTime conversion, muted playback
  and seek, a Library reference, and sixteen window captures, including
  Convert. Only the fallback portion of the packaging job was still
  running at this checkpoint.
- [Run 50519756965](https://github.com/MES30004E/mediagrabber/actions/runs/50519756965)
  on exact `e1fcbf756925d98f56874ce934172619dfd447f8` passed all jobs,
  including the frozen Python fallback queue checks through 5,000 items,
  replacement, archive round-trip and signature. It does not cover the
  later bundled native converter.
- Still needed: qualification of the latest development commit; visual
  review of the native windows and manual keyboard/fullscreen/playback
  acceptance; authorized live-site transfers; and large native queue and
  recovery checks. See
  [Native migration delivery](NATIVE_MIGRATION_DELIVERY.md) for the roadmap.

## Historical Python fallback qualification

`96a918040a81daf0d9bcf4d63aff3d7d42d99a92`, development branch
`improvement/download-reliability`; run47795430893 attempt2 passed all jobs.
Attempt1's package job never acquired a runner; an unsuccessful-job-only retry
passed without source or test changes. Successful source results were retained.
Actual native/frozen/archive reports inspected and strict four-size validator
rerun. See QA_MATRIX.md and EPHEMERAL_LIFECYCLE.md for scope and limits.

Disposable hosted archive:142,152,360bytes,
SHA256 `8f7e4124330de2871370317f795ec179a2239ba7d71394ae58b5c4cf3ffe4254`.
Strict signature and content/symlink/mode round-trip, extracted launch and owned
replacement/backup passed. This is an ad-hoc development build, not Developer ID
signing or notarisation. No artefact was published or installed.

## Release blockers

Steps and keys: [RELEASE_PROCESS.md](RELEASE_PROCESS.md).

- Q01/Q11: remaining multi-second GUI gaps and long-lived retention unresolved.
- Q08–Q10: complete duplicate/archive, interruption and queued-edit acceptance.
- U/RB/V: professional design, full visible rebrand and genuine local playback.
- D/AU/M/F: user-participating authenticated downloads, safe scoped lifetimes,
  first-run setup and route/privacy acceptance; never request raw credentials.
  Regular launch does not expose native Download controls yet: the app only
  supplies a transfer journal to that workspace after the explicit debug
  opt-in. The signed loopback smoke exercises the service directly, not the
  normal workspace's selection and confirmation path.
- R02/R05/R06: qualified component activation, stop-coordinated app replacement,
  durable failure recovery/rollback and data/session preservation.
- R07/R08: application licence/source-offer/third-party notices, supported native
  platform/codec/new-user matrix, signing/notarisation decisions and explicit
  release approval. Existing validation workflow is not a release workflow.
- Installation destination: still undecided. The current My Passport mount
  reports APFS, but no application layout or target volume was qualified for
  installation by this check. Framework symlink support must be demonstrated,
  not assumed, particularly for a candidate exFAT volume. No move/install
  to that path or /Applications and no Desktop launcher without approval.

## Publication gates

Reviewed exact source; targeted/full/native/packaged QA; full local allrefs/reflogs/
history, provider and exact-index secret scans; verify Public visibility. Known
scanner hits are a public Chrome identity key and two upstream anonymous constants,
not blanket suppressions. Any new finding must be investigated before pushing.
Keep private settings/cookies/keys/downloads/runtime/build outputs out of Git.

Development pushes may proceed after audit. Do not force-push, merge main, modify
protected Swift branches, repin the provider, publish assets/releases or replace
an installed app without the applicable explicit approval. No local admin/Xcode/
licence-gated build/signing tools. Hosted CI owns native packaging.
