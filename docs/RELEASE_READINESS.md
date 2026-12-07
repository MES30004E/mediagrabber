# Release readiness

Updated 2026-12-07. **Not ready for stable public release.** No release, uploaded
asset, user installation or notarisation is implied by CI success.

## Qualified development source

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

- Q01/Q11: remaining multi-second GUI gaps and long-lived retention unresolved.
- Q08–Q10: complete duplicate/archive, interruption and queued-edit acceptance.
- U/RB/V: professional design, full visible rebrand and genuine local playback.
- D/AU/M/F: user-participating authenticated downloads, safe scoped lifetimes,
  first-run setup and route/privacy acceptance; never request raw credentials.
- R02/R05/R06: qualified component activation, stop-coordinated app replacement,
  durable failure recovery/rollback and data/session preservation.
- R07/R08: application licence/source-offer/third-party notices, supported native
  platform/codec/new-user matrix, signing/notarisation decisions and explicit
  release approval. Existing validation workflow is not a release workflow.
- Installation destination: preferred external exFAT bundle path unresolved;
  framework symlink support must be demonstrated, not assumed. No move/install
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
