# How to iterate on iOS (cmux NEXT iPhone app)

Leo, 2026-11-29, asked for a much faster iOS dev loop: "IMPROVE ALL OF THEM".

The slow part of an iOS change was never the compile. It was the fleet queue: over the day to 2026-11-29 02:09Z a
`cmux-next-ios-sim.sh test` step waited 215 min p50 (363 min p95) to start and then ran 14 min (319 steps). An
ios-live slot is a simulator that is already booted with a warm build on a fleet Mac. Taking one is the admission,
so it has no queue. Use a slot for every edit, and for every proof run that can use one.

Nothing builds or boots a simulator on a person's Mac. Run every command below from your cmux checkout (a lane VM
works too: `reach` carries it).

## The loop

```bash
scripts/ios-live/ios-live lease take          # a free slot, already built if one is (prints HOST/SLOT; 20 min, `lease beat 60` extends)
scripts/ios-live/ios-live swift               # Swift function bodies, SwiftUI bodies: live in ~2-5 s, no relaunch
scripts/ios-live/ios-live swap                # anything else (new types, stored properties, project.yml): warm rebuild ~16 s
scripts/ios-live/ios-live shot                # ./ios-live.png; `tree` for the accessibility tree; `tap X Y`, `type TEXT`
scripts/ios-live/ios-live test test only=CmuxMobileLiveTests/LinkRecoveryTests ui=SomeUITests video
                                               # a proof run on your slot's Mac: no fleet queue, warm DerivedData
scripts/ios-live/ios-live lease release       # back at the base for the next agent (`lease drop` if you only ran `test`)
```

| Change | Command | Edit to visible |
|---|---|---|
| Body of an existing Swift function, computed property or SwiftUI `body` | `ios-live swift` | ~2 s on the host, ~5 s from another machine |
| Any other Swift, resources, `project.yml` | `ios-live swap` | ~16 s warm (a cold slot first builds the FFI and app: minutes) |
| The phone's Rust (`cmux-next-ios/rust`) | `ios-live swap` | FFI rebuild first: minutes |
| Rust behind the Mac's daemon or hostd | the daemon's live apply | ~3 s; the slot's app shows it |
| Unit and UI tests, screenshots for a PR | `ios-live test MODE ARGS` (MODE `test`, `shots` or `build`) | the run's own minutes; no queue |
| On a real iPhone | `cmux-next-ios/scripts/try.sh <PR>` from the Mac the phone is on ([TESTING-ON-YOUR-IPHONE.md](../cmux-next-ios/TESTING-ON-YOUR-IPHONE.md); first time on a Mac: [Phone builds: one-time setup](#phone-builds-one-time-setup)); live Swift on a phone: `scripts/live-code/ios-device.sh` ([live-code.md](cmux-next/live-code.md)) | a signed install, or a Mac-signed patch for body edits |

`swift` refuses a change it cannot patch (it names the functions, and a `some View` type change), and the app keeps
running: use `swap` for that change. `ios-live undo [--all]` takes patches back.

## Phone builds: one-time setup

A phone build (`try.sh`, `review.sh`) is made unsigned on the Linux build pool (`cmux-ci ios-build --what
device-app`). Your Mac only signs it with your own Apple Development identity and installs it. For that, a person
does this once per Mac:

1. Install Xcode in `/Applications/Xcode.app` and open it once. Nothing builds with it here; devicectl and the
   signing tools come with it.
2. Plug the iPhone in by USB, unlock it, tap Trust, and turn on Developer Mode (Settings > Privacy & Security >
   Developer Mode).
3. Run `cmux-next-ios/scripts/setup-device-signing.sh`. It only reads, prints one line per item (`ok`, `missing`
   or `skipped`) with the exact fix under each missing one, and exits 0 when a phone build would sign and install
   on every phone of yours.
4. If anything is missing, run `setup-device-signing.sh --fix` in a terminal. Through App Store Connect it
   registers the phone, makes an Apple Development identity if the Mac has none (the key is made on the Mac, goes
   into the login keychain, and is never printed), and makes or refreshes your own development profile,
   `cmux dev <login> wildcard`, then installs it. It asks before each App Store Connect change, and a second run
   changes nothing. It needs the team's App Store Connect API key set up in `asc` (`asc auth login`). Without
   the key, an admin runs `setup-device-signing.sh --fix --udid <UDID> --owner <login> --cert-sha1 <SHA-1>
   --out <login>.mobileprovision` (the UDID and SHA-1 are in your `check` output), and you run
   `setup-device-signing.sh install <login>.mobileprovision`.

What an agent runs: `setup-device-signing.sh check` (`--json` for one object) before the first phone build on a
Mac, and reports each missing line with its fix. It runs `--fix` only when the person asks. It adds `--yes`, which
answers each App Store Connect question, only after the person agreed to those changes. Without a terminal or
`--yes`, `--fix` lists what it would change and changes nothing.

When a phone build goes wrong:

- A phone line says `BLOCKED: signing failed`: run `check`. It names the missing piece and its fix.
- The Linux build fails, is still queued, or the cmux-ci client predates it: the script builds on a fleet Mac
  instead and says why on its `iPhone app:` line (`FALLBACK: ...`). Nothing blocks. `--mac-build` goes to the
  fleet Mac first, and `--sdk 26|27` picks the Linux build's iOS SDK (27 by default).
- A failed Linux build is not asked again for that commit; the message names the file to delete to retry it.
- On the Linux route `review.sh` reports `Simulator: not run`: that route has no simulator check. Use
  `--mac-build` when the hand-off needs one.

## Proof for a PR

`cmux ios verify` (scripts/ci/ios_verify.py) picks the flows your diff can affect and runs them. Each `test` shard
now runs on an ios-live slot of its own first (`--via auto`, the default; `CMUX_IOS_VERIFY_VIA` sets it), and goes
to the fleet simulator queue only when no slot is free or the slot gave no result. `--via fleet` is the old route;
`--workers`/`--pin-strict` and `pair-e2e` always use the fleet. The proof record says which route each run took.

A step at a SHA outside `cmux ios verify` (a script, a workflow, a bisect probe): `scripts/ci/ios-sim-run --ref SHA
--arg test --arg ui=... --artifact out.zip` takes `cmux-ci run`'s flags, runs `test`/`shots`/`build` on a slot, and
falls back to the fleet with the same flags when no slot is free.

Still look at the screenshots yourself: open `artifacts/ios-live-test/ID/evidence.zip` (or the proof comment) and put
the before and after frames in the PR body ([cmux-next-ios/CLAUDE.md](../cmux-next-ios/CLAUDE.md#prove-an-ios-fix-flowsuite-and-cmux-ios-verify)).

## Slots

- `ios-live slots` lists every slot, its base and its holder. Hosts: `IOS_LIVE_HOSTS` (default the reserved ios
  pool: aws-m4pro-1, aws-m4pro-7, cmux25 to cmux33), 3 slots each.
- A supervisor on each slot host keeps the first slot built at the tip of `feat-cmux-next` (rebuilt nice'd within
  30 min of a base move, its test tree warmed too), and `lease take` hands out an already built slot before a cold
  one. A cold slot costs an FFI and app build first (over 15 min on a loaded host, 2026-11-29).
- A person's own slot (it never lapses, is never reset): `ios-live person create NAME`, then `ios-live --person NAME swift`.
- All the details: [scripts/ios-live/README.md](../scripts/ios-live/README.md).

## Batch tests on Linux

The fleet's Linux phone pool boots Apple's iOS runtime on Linux, and `scripts/ci/ios-sim-linux-test.sh` runs the kit's XCTest bundles
on a Linux pool phone (queue 0.2 min p50 over the same day, 22 min run). pr-pipeline's ios-kit step uses it when
`vars.CMUX_IOS_SIM_LINUX` is `shadow` or `on` (`scripts/ci/ios-sim-pool.sh`). It runs prebuilt products, so it
takes no live Swift and is not the edit loop.
