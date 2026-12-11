# cmux-next release candidates

A release candidate (RC) is what stable cmux-next would ship: `cmux.app`, bundle id `com.cmuxterm.app`
(classic stable's own id: a cmux-next release takes classic's place and updates it in place),
Developer ID `7WLXT3NR37`, notarized, its appcast signed with the stable Sparkle key. It comes from a
landed `feat-cmux-next` commit, and only its version and build number differ from that commit. Every
RC goes to the handoff TEST feed, and no shipped build reads it:

    https://github.com/manaflow-ai/cmux-next-handoff-test/releases/latest/download/appcast.xml

`cut` and `publish` never touch production. Only `promote` does: it ships a published RC as
`v<version>` (below).

## Cut one

Run it from any `feat-cmux-next` checkout on a Mac. You need `gh` signed in as a repository admin,
because the `rc branches: admin only` ruleset guards `rc/**`:

```sh
python3 scripts/cmux-next/release_candidate.py plan          # what cut would do; changes nothing
python3 scripts/cmux-next/release_candidate.py cut           # asks once, then pushes and dispatches
#   ... about an hour later, when build-sign-notarize is green:
python3 scripts/cmux-next/release_candidate.py publish --run <run id cut printed> [--notes "what to test"]
python3 scripts/cmux-next/release_candidate.py list          # published RCs and their branches
python3 scripts/cmux-next/release_candidate.py promote --rc <N>   # production; asks you to type the tag
```

`cut --sha <commit>` cuts from an older commit on `feat-cmux-next`. `--build N` sets a higher build number.
`--version X.Y.Z` sets the version (default: the commit's `MARKETING_VERSION`, 1.0.0 today), so a 1.0.1
needs no pbxproj change.

What `cut` does:

1. Picks the RC number, one above every `rc/cmux-next-{rc,dry,handoff-dry}-<N>` branch and every
   `rc<N>-b<B>` release. The hand-made RCs 7 to 9 count, so the first RC from this tool is RC 10.
2. Picks the build number, the largest of three: the last RC's build + 1, classic stable's build + 1
   (read from `files.cmux.com/stable/appcast.xml`), and the commit's `CURRENT_PROJECT_VERSION`. That
   makes every RC an update for classic and for every earlier RC. Sparkle compares only the build number.
3. Verifies that the commit's `cmux-tui` tree is already published on `files.cmux.com` (`pin-cmux-tui.sh verify-key`), so `cut` fails immediately instead of burning an RC branch and waiting 45 minutes in `release.yml`. Pass `--allow-unpublished-tui` to let `release.yml` wait for an in-flight `cmux-tui-artifacts.yml` run.
4. Writes one commit on top of the source commit, made with git plumbing (no working tree is
   touched). It sets `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist` to
   the version and build number. The pbxproj is left alone, so its freeze doesn't apply, and neither
   does classic's frozen list. `tests/test_ci_sparkle_build_monotonic.sh` reads the pinned build, so the
   RC commit passes the tag push's guard as is (this closes runbook blocker B1 for promoted RCs). The commit message
   carries `[skip ci]`, and `nightly.yml` also explicitly excludes `rc/cmux-next-**` in both its push
   filter and `decide` job (`scripts/ci/nightly-steps/decide.cjs`), so `rc/cmux-next-*` branches can never publish to the classic `files.cmux.com/rc` channel.
5. Pushes it as `rc/cmux-next-rc-<N>`, refusing a branch that already exists. Then it dispatches
   `release.yml` on that branch. Off a tag, `release.yml` is a dry run: it builds, signs, notarizes
   and staples the DMG, stamps `CMUXCommit` into `Info.plist`, signs the appcast, skips
   `generate-ios-screenshots`, and uploads the artifact `cmux-release-dry-run` (kept 7
   days). It publishes nothing. The `release` environment admits `rc/**`.

What `publish` does:

1. Waits for nothing. It refuses until the run's `build-sign-notarize` (or Blacksmith fallback) job is green.
2. Reads the RC number, build and source commit back from the run's head commit. It refuses any
   run whose head commit `cut` did not make.
3. Downloads the artifact and checks the DMG's `cmux.app`: bundle id, `CFBundleVersion`, a
   `CMUXCommit` that matches the run's head, the Developer ID team, `codesign --verify --deep --strict`
   and Gatekeeper.
4. Points the appcast's enclosure and `sparkle:fullReleaseNotesLink` at the test release
   (`classic-handoff-test-feed.py`, which strips `sparkle:deltas` and refuses any remaining
   production URLs or channel-tagged items). The EdDSA signature covers the DMG bytes, not the URL,
   so it stays valid.
5. Creates release `rc<N>-b<B>` in `manaflow-ai/cmux-next-handoff-test` as Latest, with
   `cmux-macos.dmg` and `appcast.xml`. From that moment, every classic install switched to the test
   feed is offered the RC.

Note on installed RCs: the app inside the RC DMG embeds the production `SUFeedURL` (so it tests the
real production bundle and will automatically update once a higher-build official stable release ships).
Installed RCs therefore do **not** auto-update to newer RCs; download the newer RC's DMG directly to move
from RC N to RC N+1.

## Promote one to production

```sh
python3 scripts/cmux-next/release_candidate.py promote --rc <N>
```

It refuses unless all of these hold:

- RC N was published (`rc<N>-b<B>` exists, so its DMG passed `publish`'s checks).
- The head of `rc/cmux-next-rc-<N>` is the commit `cut` made, and the commit pins that version and build.
- `v<version>` doesn't exist yet.
- The version is above the latest stable release.
- The build is above the one the stable feed serves now.

It prints the plan, then asks you to type the tag. It makes one release commit with the RC commit's
exact tree, because GitHub starts no push workflow for a tag on a `[skip ci]` commit. It then pushes
that commit as the tag (the `release tags` ruleset allows only repo admins). The tag push runs
`release.yml` for real. It builds and signs the same tree again: the source is the same, but the bits
are not the RC's DMG. It publishes the GitHub release as Latest, the appcasts on the release and on
`files.cmux.com/stable`, and the Homebrew cask. Every classic install on the stable feed then updates
to cmux-next under the same bundle id.

Before the first promotion, go through the go-live preconditions in the
[runbook](../../plans/cmux-next/classic-handoff-go-live-RUNBOOK.md): open blockers (Intel B6/B6b, phased
rollout B9), the changelog, and the kill switch. `promote` checks the version and build mechanics only.

## Try one

- From classic (the update path): [classic-handoff-test.md](classic-handoff-test.md). The switch reads
  `releases/latest`, so it always offers the newest RC.
- Fresh: download `cmux-macos.dmg` from the release. It is the production bundle id, so it replaces
  `/Applications/cmux.app`. Use a test Mac or a test user.

## When something fails

- The signing job is red: rerun its failed jobs (`gh run rerun <id> --failed`), then `publish`. A rerun
  builds the same commit.
- The artifact expired (7 days): cut a new RC. RC numbers are cheap, and a gap in them is fine.
- A bad RC is published: delete that release in the test repository. `releases/latest` falls back
  to the one before, and installs already on the bad build stay there until a newer RC ships.
  Build numbers never go down.

## Not yet

- Intel: the RC is Apple silicon only (runbook B6, B6b).
- Promoting the RC's exact DMG: `release.yml` rebuilds on the tag. Reusing the dry run's signed DMG
  would need a publish-only path in `release.yml`.
- An RC from a GitHub button: a workflow would need the release App on the `rc/**` ruleset's bypass
  list, plus write access to the test repository. Today a repo admin runs the script.
