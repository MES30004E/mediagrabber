# Native release process

How a version of the native app is built, signed and published. **Nothing has been
released.** Every step that others can see is run by the owner, never by an agent
or by GitHub on its own.

| Step | Who | What it does |
| --- | --- | --- |
| Create the key | Owner, once | Makes the private key that proves a release is genuine |
| Set the version | Anyone | Edits `swift/VERSION` |
| Push the tag | Owner | GitHub builds an unsigned candidate |
| Sign | Owner | Turns the candidate into release files on the owner's Mac |
| Publish | Owner | Creates a draft on GitHub, checks it, then publishes it |

## Before the first release

`sign` refuses while any of these is true and lists them all:

- MediaGrabber has no licence file of its own. The owner must choose one. The app
  bundles FFmpeg built with x264 and x265, which are under the GPL, so take that
  into account.
- No release key exists, or the app was built without it.
- It is a development build, has uncommitted changes, or its version tag points at
  another commit.
- Its FFmpeg is the local prebuilt copy, or a third-party notice is missing.

It cannot check everything. Confirm by hand that the source offer for the bundled
GPL tools is published with the release, and that the open rows in
[release readiness](RELEASE_READINESS.md) are acceptable.

## 1. Create the key (once)

Run this yourself, with a folder outside every Git project:

```sh
.venv/bin/python scripts/native_release.py create-key "/full/path/MediaGrabber release key"
```

It asks for a passphrase, writes the encrypted private key, and writes the public
half to `resources/update-public-key.txt`. Commit the public half. Never commit,
upload or paste the private key or passphrase.

**Back up both.** Installed copies accept only updates signed with the key they
were built with. If the private key is lost, or replaced, those copies can never
update again and people must download the app afresh. If it is stolen, whoever has
it still needs write access to the GitHub releases to reach anyone.

Apps built before the key exists refuse all updates and do not contact GitHub.

## 2. Set the version

Edit `swift/VERSION`, for example `0.2.0`. It is the only place the native version
is set. The Python app has its own in `pyproject.toml`. Commit, push, and wait for
Migration validation to pass on that commit.

## 3. Build the candidate

```sh
git tag v0.2.0
git push origin v0.2.0
```

`native-release-candidate.yml` checks that the tag matches the version, builds
FFmpeg and the provider from verified source, and builds the app. It has
read-only access and no secrets, so it cannot sign or publish. The candidate is
kept for 7 days as a workflow artifact. The repository is public, so anyone signed
in to GitHub can download it, but no copy of the app would accept it as an update.

This workflow has not run on GitHub yet: it needs a tag. Expect to fix something
the first time.

## 4. Sign

Download and unzip the artifact, then:

```sh
.venv/bin/python scripts/native_release.py sign "/path/candidate" "/full/path/MediaGrabber release key" "/path/release" --approve 0.2.0
```

It unpacks and checks the app, confirms the app trusts this key, signs, and then
offers the finished files to the app's own updater. The result is written only if
the updater accepts it. Edit `RELEASE_NOTES.md` afterwards; it is not signed.

| File | Purpose |
| --- | --- |
| `MediaGrabber-Native-VERSION-macos-arm64.tar.gz` | The app |
| `native-release.json` | Version, commit, archive checksum and a digest of the exact app contents |
| `native-release.json.sig` | Ed25519 signature of that file |
| `SHA256SUMS`, `RELEASE_NOTES.md` | For people |

## 5. Publish

`sign` prints a `gh release create … --draft` command. Run it, check the draft in a
browser, then publish it there. Mark it as the latest release: the app looks only
at that one. Upload the files unchanged.

To withdraw a release, delete it or mark an older one as latest. That stops new
downloads but does not remove it from Macs that already updated. Fix the problem
in a higher version, because the app never installs a lower one from GitHub.

## Rehearsal

```sh
.venv/bin/python scripts/check_native_update.py MediaGrabber.app EMPTY_FOLDER
```

This makes a throwaway key that is never saved, signs made-up releases with the
real tool, and updates a copy of the packaged app for real. It also checks that a
release signed with any other key is refused. A rehearsal skips the readiness
checks, so it refuses to run with the project's real key.

## Limits

The app is ad-hoc signed and not notarised, so macOS may warn on first open. The
release key protects updates, not that first download. A Developer ID would cover
both and needs a paid Apple account.
