# cmux-next release candidates

A release candidate (RC) is what stable cmux-next would ship: `cmux.app`, bundle id `com.cmuxterm.app`,
Developer ID `7WLXT3NR37`, notarized, its appcast signed with the stable Sparkle key. It comes from a
landed `feat-cmux-next` commit, and only one thing differs from that commit: the build number. Every
RC goes to the handoff TEST feed, and no shipped build reads it:

    https://github.com/manaflow-ai/cmux-next-handoff-test/releases/latest/download/appcast.xml

Production is never touched. Nothing is uploaded to `manaflow-ai/cmux` releases,
`files.cmux.com/stable` or the Homebrew cask; that is the tag push in the
[go-live runbook](../../plans/cmux-next/classic-handoff-go-live-RUNBOOK.md).

## Cut one

Run it from any `feat-cmux-next` checkout on a Mac. You need `gh` signed in as a repository admin,
because the `rc branches: admin only` ruleset guards `rc/**`:

```sh
python3 scripts/cmux-next/release_candidate.py plan          # what cut would do; changes nothing
python3 scripts/cmux-next/release_candidate.py cut           # asks once, then pushes and dispatches
#   ... about an hour later, when build-sign-notarize is green:
python3 scripts/cmux-next/release_candidate.py publish --run <run id cut printed> [--notes "what to test"]
python3 scripts/cmux-next/release_candidate.py list          # published RCs and their branches
```

`cut --sha <commit>` cuts from an older commit on `feat-cmux-next`. `--build N` sets a higher build number.

What `cut` does:

1. Picks the RC number, one above every `rc/cmux-next-{rc,dry,handoff-dry}-<N>` branch and every
   `rc<N>-b<B>` release. The hand-made RCs 7 to 9 count, so the first RC from this tool is RC 10.
2. Picks the build number, the largest of three: the last RC's build + 1, classic stable's build + 1
   (read from `files.cmux.com/stable/appcast.xml`), and the commit's `CURRENT_PROJECT_VERSION`. That
   makes every RC an update for classic and for every earlier RC. Sparkle compares only the build number.
3. Writes one commit on top of the source commit, made with git plumbing (no working tree is
   touched). It sets `CFBundleVersion` in `Resources/Info.plist` to the build number. The pbxproj is
   left alone (go-live blocker B1 still holds), and so is classic's frozen list. The commit message
   carries `[skip ci]`, so the push starts neither nightly.yml's classic `rc/**` channel nor any other
   push CI.
4. Pushes it as `rc/cmux-next-rc-<N>`, refusing a branch that already exists. Then it dispatches
   `release.yml` on that branch. Off a tag, `release.yml` is a dry run: it builds, signs, notarizes
   and staples the DMG, signs the appcast, and uploads the artifact `cmux-release-dry-run` (kept 7
   days). It publishes nothing. The `release` environment admits `rc/**`.

What `publish` does:

1. Waits for nothing. It refuses until the run's `build-sign-notarize` job is green. The iOS
   screenshot job may fail a release run without touching the DMG, so it does not count.
2. Reads the RC number, build and source commit back from the run's head commit. It refuses any
   run whose head commit `cut` did not make.
3. Downloads the artifact and checks the DMG's `cmux.app`: bundle id, `CFBundleVersion`, a
   `CMUXCommit` that matches the run's head, the Developer ID team, `codesign --verify --deep --strict`
   and Gatekeeper.
4. Points the appcast's enclosure at the test release (`classic-handoff-test-feed.py`, which refuses
   production URLs and channel-tagged items). The EdDSA signature covers the bytes, not the URL,
   so it stays valid.
5. Creates release `rc<N>-b<B>` in `manaflow-ai/cmux-next-handoff-test` as Latest, with
   `cmux-macos.dmg` and `appcast.xml`. From that moment, every classic install switched to the test
   feed is offered the RC.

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
- An RC from a GitHub button: a workflow would need the release App on the `rc/**` ruleset's bypass
  list, plus write access to the test repository. Today a repo admin runs the script.
