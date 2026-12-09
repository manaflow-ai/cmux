# cmux β: the public TestFlight beta

cmux β is the public beta of the cmux-next iPhone app. It is its own App Store Connect app:

| | |
| --- | --- |
| App Store Connect app | "cmux β", app id 6843544087 |
| Bundle id | `com.cmux.app.beta` (extensions `com.cmux.app.beta.notification-content`, `com.cmux.app.beta.notification-service`) |
| Build configuration | `Beta` in `cmux-next-ios/project.yml`: the `AppStore` build (production backend, compile conditions, push, Sign in with Apple, entitlements) with its own bundle id, display name "cmux β", instance label BETA, version and "cmux Beta CI" signing profiles |
| Team group | "cmux team" (internal; gets every build) |
| Public group | "Public Beta" (external, with the public TestFlight link) |

Nothing builds cmux β on its own. Each release candidate (RC) is cut by a person, goes to the team first, and
reaches the public only when a person promotes that same build after the team has checked it.

## Who can cut or promote an RC

An admin or a maintainer of `manaflow-ai/cmux`: the people who may also change the admin-only `rc/` branches the
workflows run on. Each workflow's first job, `guard`, checks the role of the person who started the run and refuses
bots. "Re-run failed jobs" keeps a passed guard, so every job that holds a secret checks the person who started that
attempt again before it reads one. Both workflows run only when dispatched: no push, pull request, schedule or other
workflow starts them.

## 1. Cut an RC for the team

```sh
gh workflow run ios-beta-testflight.yml --ref rc/cnx-ios-builder \
  -f sha=<feat-cmux-next commit, 40 hex, or a tag> -f version=1.0.0 -f rc=1
```

Optional inputs:

- `branch`: the branch that has the commit. The default is `feat-cmux-next`; an `rc/` branch (only admins can push
  one) builds a commit feat-cmux-next does not have yet, such as a fix on top of an RC. Put `[skip ci]` in the
  pushed commit's message: every push to `rc/**` also starts the Mac nightly (`nightly.yml`), which publishes the
  branch to the Mac RC channel. Dispatch still runs a `[skip ci]` commit.
- `what_to_test`: the note testers see. Empty lists the changes since the last cmux β build (the Changelog lines of
  the pull requests merged since then). Tester-facing notes contain testing instructions and changes, without
  RC numbers, branch names or commit hashes. Release details remain in the workflow summary and archive job name.
- `base`: for the default note, the commit to list changes from instead of the last cmux β build's. The default
  reads legacy notes or the exact build number in the latest 20 beta workflow runs' archive job names; supply
  `base` when that history is unavailable, including the first cut after promoting an older build whose legacy
  header was removed (its archive job predates the source record).

The run:

1. checks who started it, the inputs, and that the commit is on `feat-cmux-next` (or the `rc/` branch given);
2. picks the version and build number (below);
3. archives the commit's own code with no secret, then signs it with the builder branch's scripts, validates it
   with Apple and uploads it;
4. waits for processing; then its own job (`distribute`, which a failure lets you re-run alone without uploading
   again) answers export compliance (the app uses no non-exempt encryption), sets What to Test (en-US) and checks
   that the build is in "cmux team";
5. invites every "cmux team" tester App Store Connect has not invited yet. Apple refuses an invitation until the
   app has a build testers can install, so the first RC is what invites the team.

It never adds the build to "Public Beta", never submits it for Beta App Review, and never touches App Review or an
App Store version. The run's summary gives the build number to promote.

### Versions and build numbers

- The version is the `version` input. It must not be below the highest version cmux β already has: TestFlight
  lists the highest version first, so a lower one would sit under it.
- Within one version, each RC number must be above every RC that version already has. A new version starts again
  at RC 1.
- The build number is `<UTC yyyymmddHHMMSS>.<rc>`, for example `20261206041500.1`. It always climbs, and
  TestFlight shows the RC in it.

## 2. Promote that build to the public

Once the team has checked the build, promote the same build. Nothing is rebuilt:

```sh
gh workflow run ios-beta-promote.yml --ref rc/cnx-ios-builder -f build_number=<the RC's build number>
```

Optional: `what_to_test` replaces the build's note for public testers. Promotion also removes the old generated
RC/commit header and baseline hash from existing notes.

Before it changes anything, the run refuses unless the build:

- exists on cmux β and is processed (VALID);
- is in "cmux team";
- has a What to Test note;
- has not been rejected or expired;

and unless the app's Beta App Review setup is filled in: the en-US test information (Beta App Description, feedback
email) and the review contact (and the demo account's name when one is required).

If those hold, it adds the build to "Public Beta", sets the new What to Test if one was given, and submits the build
for Beta App Review. Apple releases it to the public link once the review approves it. A
build already waiting for or past review is not submitted twice. The promotion never archives, signs or uploads.

## Repository variables

| Variable | Default | |
| --- | --- | --- |
| `IOS_BETA_APP_ID` | `6843544087` | the App Store Connect app |
| `IOS_BETA_TEAM_GROUP` | `cmux team` | the internal group every RC goes to |
| `IOS_BETA_PUBLIC_GROUP` | `Public Beta` | the external group a promotion adds the build to |

## Where things live

- `.github/workflows/ios-beta-testflight.yml`: cut an RC for the team.
- `.github/workflows/ios-beta-promote.yml`: promote a checked build to the public.
- `scripts/ci/ios_beta_testflight.py`: the guard, version and build number, What to Test, the team hand-off and
  invitations, the promotion.
- `tests/test_ios_beta_testflight.py`: what these promise, including that only a dispatch runs them, that the guard
  runs first, that a cut never reaches the public and that a promotion never builds.
- `cmux-next-ios/scripts/testflight-build.sh --config Beta`: the build, signing and upload.
