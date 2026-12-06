# cmux-next iPhone app: agent notes

For work under `cmux-next-ios/`, the NEXT iPhone app. The root [CLAUDE.md](../CLAUDE.md) still applies.
This is the iPhone app. `ios/` is the retired classic app: don't change or install it. iOS is
Aziz's area (`azooz2003-bit`).

Maintainers: team-specific workflow notes live in the maintainers' private docs.

## See your change: edit to visible

Nothing builds or boots a simulator on the person's Mac (root rule). Pick the fastest route that
covers your change.

Start with [docs/ios-iterate.md](../docs/ios-iterate.md): the one-page loop (take a slot, `swift`/`swap`, `test`).

| Route | Edit to visible | Use it for |
|---|---|---|
| Swift live code, `scripts/ios-live/ios-live swift` (on `feat-cmux-next` since [#56413](https://github.com/manaflow-ai/cmux/pull/56413), 2026-11-25) | about 2 s on the host, 5 s from another machine | Function and SwiftUI `body` edits, no rebuild or relaunch. DEBUG simulator builds only. A patch that changes a `some View` type is refused; use `swap` for those |
| Always-on simulator, `scripts/ios-live/ios-live swap` ([#45435](https://github.com/manaflow-ai/cmux/pull/45435)): your checkout's diff, warm-rebuilt and relaunched | about 16 s | Any change, from any checkout, no simulator step. `ios-live lease take` first (it hands out an already built slot first); `shot`, `tree`, `status`, `log` need no lease. See `scripts/ios-live/README.md` |
| A proof run on your slot's Mac: `ios-live test test only=... ui=... video` | the run's own minutes, no fleet queue | The same `cmux-next-ios-sim.sh` modes (`test`, `shots`, `build`) with warm DerivedData; evidence in `artifacts/ios-live-test/ID/`. `cmux ios verify` uses it for its shards by default |
| A step at a SHA from anywhere (scripts, workflows): `scripts/ci/ios-sim-run --ref SHA --arg MODE ...` (`cmux-ci run`'s flags) | the run's own minutes on a slot; the fleet's queue only when no slot is free | `test`, `shots`, `build` go to a slot; other modes, pinned hosts and sign-in steps go straight to the fleet |
| Fleet simulator step: `cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh ...` | queue 215 min p50 on 2026-11-28/29, then the run | Modes a slot does not take (`pair-e2e`, `bench`, `clips`, `release-build`, pinned hosts); modes are in the script's header |

What CI runs on a PR into `feat-cmux-next` (checked against the workflows on 2026-11-23):

- Kit tests (`cmux-next-ios-kit.yml`, about 17 min): run with no label on a PR touching `cmux-next-ios/**` or
  a package CmuxMobileKit links. `scripts/ci/ios_runner_pool.py` picks one of our Macs (a fork PR gets a
  Blacksmith Mac). A tree that already passed is skipped (same-tree reuse). The instant-list bench steps are
  advisory: they warn, never fail the job.
- App Review gate (`ios-review-gate.yml`): skipped on the PR unless it is labeled `full-ci`; the
  `feat-cmux-next` push after the merge runs it.
- `ios-e2e.yml`: its tailnet jobs skip on PRs while the repo variable `IOS_E2E_PR_TAILNET` isn't `true`; a
  dispatch runs them.
- `billing.yml`: its StoreKit lane runs on a Mac when the PR touches `Packages/iOS/CmuxMobileBilling/**` or
  billing files in the app.
- Most Linux jobs on our own branches run on the `cmux-linux` label (cmux#48644); fork PRs use
  `ubuntu-24.04`. A few, such as the kit's `runner` job, still pick from `RUNNER_POOLS`.

## Prove an iOS fix: FlowSuite and `cmux ios verify`

Aziz's iOS testing notes, which used to be private team docs, now live in the repo as runnable checks:
[FlowSuite/](FlowSuite/README.md) (`flows.json`: each flow that broke before, its tests and the paths that
can break it), [FlowSuite/CHECKLIST.md](FlowSuite/CHECKLIST.md) (what still needs a person, and why) and
[FlowSuite/REGRESSIONS-2026-11.md](FlowSuite/REGRESSIONS-2026-11.md) (why each November regression
shipped). You need no other checkout to use them.

1. **Run it on the pushed head.** `cmux ios verify` (or `--pr N`; `--plan` lists the flows and runs
   nothing). It merges the moved base in, runs the flows your diff can affect on fleet simulators, diffs
   every screenshot against the last passing proof merged into the base, and posts the proof that the
   `cmux/ios-fast` gate reads. Without fleet access, run
   `python3 -I cmux-next-ios/FlowSuite/select_flows.py --base origin/feat-cmux-next --sim-args` and then
   one `scripts/ci/cmux-next-ios-sim.sh test only=... ui=... video` per line it prints.
2. **Look at the screenshots yourself.** A green proof is not "fixed". Open the before and after frames of
   the screen you changed from `artifacts/ios-sim/evidence.zip` (or the proof comment) and check that they show
   what the PR claims. Put them in the PR body, cropped to the screen, the before frame from the base.
   Leo, 2026-11-27, about the Workspaces row highlight and the terminal skeleton: "i think even y'all didnt
   even look at sceenshots for those". A screen that changes more than the diff threshold fails the proof
   unless the body has `Visual-change: <screen>: <why>`.
3. **Every iOS regression fix adds a flow, in the same PR.** Add a test that fails on the broken build
   (a UI test that saves a frame of the bad state), a `FlowSuite/flows/<id>.json` file whose `source` is
   `regression:N`, and a row in the FlowSuite table. `select_flows.py --check` (in `test_select_flows.py`)
   fails a row that has no flow, or a flow that names a suite that no longer exists. Each later PR that touches
   those paths then runs the flow with no extra step.
4. **Check what the phone runs, not what the source says.** A merge is not in anyone's hand until a
   TestFlight `cmux INTERNAL` build carries the merge commit
   ([TESTING-ON-YOUR-IPHONE.md](TESTING-ON-YOUR-IPHONE.md)). Report that build's number when you say a
   fix is out.

## Try a PR on the person's phone: cmux Dev

The person's own page for every way onto their phone, cmux INTERNAL and iPhone YOLO included: [TESTING-ON-YOUR-IPHONE.md](TESTING-ON-YOUR-IPHONE.md).

`cmux-next-ios/scripts/try.sh <PR|branch|sha|.>`, from the Mac the phone is attached to, puts that commit on every
connected iPhone as **cmux Dev** (`dev.cmux.mobile.dev`): the iPhone twin of `cmux app try PR`. One app that
every try replaces in place, so its sign-in and its pairing with the person's NIGHTLY Mac stay; it has no dev tag,
so it shows their real data (the Demo build's rule). Only the unsigned device app is built, keyed by the commit
and cached on the Mac: on the Linux build pool (`cmux-ci ios-build --what device-app --tag dev --sdk 27`), else,
saying why, by the fleet Mac step (`cmux-next-ios-sim.sh try`). The Mac signs, installs and launches it.
`--mac-build` goes to the fleet Mac first, `--sdk 26|27` picks the Linux build's iOS SDK (default 27).
`--sign-in` signs it in with the `personal` profile (first install), `--backend ORIGIN` points it at another
Cloud backend, `try.sh status` lists the last tries with their times, cold Linux and fleet Mac builds apart. A
Mac signs only after its one-time setup: `scripts/setup-device-signing.sh`
([docs/ios-iterate.md](../docs/ios-iterate.md#phone-builds-one-time-setup)).

A pull request does not build the cmux Dev device app. `try.sh N` builds that commit when someone runs it, then
signs and installs. In cmux Dev, Settings > Developer > Try a Pull Request lists the
open iPhone PRs (`try.sh list`) with their build state and installs one through the Mac's hostd (`try-pr`,
PROTOCOL.md). That Mac needs the script linked once: `ln -s <checkout>/cmux-next-ios/scripts/try.sh ~/.config/cmux/try.sh`
(or `CMUX_MOBILE_TRY_SH`), with gh signed in and the cmux-ci client installed.

## Developer switches: two variants in one build

Where two lanes build the same thing differently, one DEBUG/Demo build carries both and a switch picks
one at runtime. A switch is a String in `UserDefaults.standard` under `devswitch.<name>` (dotted, e.g.
`tabs.history`); feature code reads it with `@AppStorage("devswitch.<name>")` and treats a missing or
unknown value as its default. Adding one is its own file,
`CmuxMobileKit/Sources/CmuxMobileModel/DevSwitches/DevSwitch+<Name>.swift`, and one `.name,` line at the end of
`DevSwitches/DevSwitchCatalog.swift` (that list merges with the repo's insertions driver, so two lanes that each append a line both keep theirs). Flip it from Settings > Developer > Switches,
the link `cmux-dev://switch?name=NAME&value=VALUE` (`&reset=1`, or `?reset=1` for all), or the Mac:
`scripts/switch.sh [--tag TAG] [--sim UDID | --device UDID] list | get NAME | set NAME VALUE | reset [NAME]`.
It applies live, without navigating. Builds without the Developer page ignore the link and remove every
stored switch at launch.

## Hand-off command

This is the ["Finishing a task"](../skills/cmux-dev-workflow/references/finishing-a-task.md) hand-off for the
iPhone app. Its phone leg passed end to end on 2026-11-18 on a real iPhone 16 Plus (tag
`phone-e2e-1118`, [#46718](https://github.com/manaflow-ai/cmux/pull/46718)) in all three modes:
default, `--manual-pairing` and `--no-auth`. Report any failure as the phone's blocker. It leaves the task's build on every connected iPhone,
signed in and paired with the same-tag Mac build, from one command at the pushed head:

```bash
cmux-next-ios/scripts/review.sh --tag <task-slug> [--target-worker <simulator worker>] [--manual-pairing | --approve-first | --no-auth] [--backend dev|tag-stack|<origin>] [--mac-build] [--sdk 26|27]
```

The iPhone app comes from the Linux build pool (`cmux-ci ios-build --what device-app --tag <task-slug>`) while the
Mac app builds. When that build fails, is still queued or the cmux-ci client predates it, the fleet Mac step builds
it with its simulator check instead, and the report's `iPhone app:` line says `FALLBACK: <why>`; a Linux-only
failure never blocks the hand-off. `--mac-build` goes to the fleet Mac step first (with its simulator check);
`--sdk 26|27` picks the Linux build's iOS SDK (default 27).

When the person is waiting on the phone right now, add `--urgent`: the iPhone step goes ahead of the
simulator queue and the Mac build moves up the Mac queue, each logged with the reason. An agent's own
end-of-task run does not use it. A step that ends because no sign-in session reached it from this Mac
is sent once more by itself.

**Backend.** Both apps talk to the tag's own backend stack by default. `review.sh` runs
`scripts/cmux-next/cloud-dev-stack.sh up --tag <task-slug>` beside the builds, then:
- the Mac app gets the stack's tailnet origin (`backend.json`);
- the phone gets its public origin, `https://api.s<N>.wdev.cmux.dev`, which works off the tailnet
  behind the authenticating gateway. Its readiness receipt must name the stack's mobile Worker. When
  every public slot is held, the phone gets the tailnet origin too, and the `Backend:` line says
  "tailnet only".

The report's `Backend:` line names both. An `up` that fails falls back to the shared dev Workers,
with the reason on that line. `--backend dev` keeps the shared dev Workers and touches no stack.
`--backend tag-stack` uses the stack as it is, with no `up`. The allowlist and its threat model:
[SECURITY.md](SECURITY.md), "A tag's own Cloud backend".

The default is the rule for every dev build on a phone: signed in with the `personal` account and
paired with the same-tag Mac at once, and still both after the person relaunches the app or the
Mac. Those relaunches run the app's production persistence path: a launch with no
`CMUX_MOBILE_STACK_*` has no auto-login credentials, so the session comes back from the Keychain
token store the same way it does in Release, and the pairing state is the app's own. The
flags are for checking the other paths, and are never the hand-off:

| Flag | The phone | The proof | Its report line |
| --- | --- | --- | --- |
| (none) | signed in, paired with the tagged Mac (its dev auto-approve; the launch names the Mac to focus) | signed in, paired, linked; again after a credential-free relaunch, through TURN after a relay-only relaunch, and after the Mac app restarts | `installed, signed in (auto_login), paired and linked with <Mac> over WireGuard, direct LAN; ...; relay-only relaunch (TURN only, as a phone away from home): ... via TURN; ...` |
| `--manual-pairing` | signed in; no Mac named, so the person picks and pairs by hand | signed in, and still after a credential-free relaunch; no pairing checks, no Mac restart | `installed, signed in (auto_login); credential-free relaunch: signed in (restored); pairing left to you (--manual-pairing)` |
| `--approve-first` | signed in; the tagged Mac starts (again, if it runs) with `CMUX_NEXT_IPHONE_APPROVE_FIRST=1`, so its dev auto-approve is off and it shows "Allow “<phone>” (<key>) to connect to this Mac?" | the phone picks the tagged Mac; the Mac itself shows the request and the prompt (`review_mac.py allow-state`), said before the wait with the Mac's name and app; the person's Allow pairs it (`CNX_REVIEW_ALLOW_TIMEOUT`, 600 s); then a credential-free relaunch is linked and the Mac lists it paired and connected; no Mac restart. A phone that Mac paired before is reported "not asked" | `installed, signed in (auto_login), asked the tagged Mac “<Mac>” (cmux DEV <tag>), which showed “Allow …”; allowed on the Mac (--approve-first); credential-free relaunch: ...`, or unattended `waiting for Allow on the Mac: nobody pressed Allow in 600 s. The tagged Mac “<Mac>” (cmux DEV <tag>) shows “Allow …”, and the phone is signed in and waiting for it, not linked yet. Next: ...` |
| `--no-auth` | no credentials, no Mac named; the first launch clears the tag's stored session with the DEBUG-only `CMUX_MOBILE_CLEAR_AUTH=1` (compiled out of Release) | the receipt says signed out (welcome screen), and a plain relaunch is still signed out | `installed, not signed in (--no-auth): ...; relaunch: still signed out` |

A tagged dev Mac (DEBUG `com.cmuxterm.app.debug.<tag>`) pairs its own tag's iPhone app
(`dev.cmux.mobile.<tag>`) of the signed-in account without the Allow prompt, so a phone opened by
hand or through the Tag Opener link pairs at once too; a machine, another account or another tag's
phone still asks, and another build's dev iPhone app asks NIGHTLY, release and other tags only
quietly (Settings > Mobile, no prompt). `--approve-first` turns it off for the run, to check the
Allow prompt itself; a phone already paired with that Mac is not asked again (remove it in Settings
> Mobile first). The readiness receipt's `paired_macs` is the phone's focused Mac (picked from the
account's Mac list), not a Mac that let it in: only `linked: true` means paired, and the hand-off never
calls a Mac it merely picked "paired". The rules and their safety argument: [SECURITY.md](SECURITY.md) "Dev auto-approve".

`--no-auth` implies no pairing; given both, `--no-auth` wins.

Every linked verdict names how the link travels, from the receipt's focused Mac (`transport`, `path`,
`tailnet`; `DogfoodReadiness.Route`): `over WireGuard, direct LAN`, `direct over the tailnet`,
`direct over the internet`, `via TURN` or `via TURN over TLS`. Every build dials WireGuard and offers
each interface's addresses, Tailscale's 100.64.0.0/10 ones too, so with Tailscale on the phone and the
Mac a link at home can ride the tailnet, a path no user without Tailscale takes. The relay-only
relaunch (the default mode, after the credential-free one) is that same cold launch plus only
`CMUX_MOBILE_DEV_RELAY_ONLY=1`, which makes the Rust link skip every direct path: it must link via
TURN, the path a phone away from home takes. `--forbid-tailnet` (any mode) makes a tailnet path a
failure: `linked with <Mac> over the tailnet (--forbid-tailnet): ...`.

It does, in order, and exits non-zero if any phone fails a check or none is connected:

1. Builds at the pushed head: the tagged cmux NEXT Mac app (Tag Opener
   `http://127.0.0.1:17320/<task-slug>`), and the iPhone app's unsigned device app on the Linux build pool
   (bundle `dev.cmux.mobile.<task-slug>`, "cmux <task-slug>", Demo configuration, no simulator check). With
   `--mac-build`, or when the Linux build falls back, one simulator step
   (`cmux-next-ios-sim.sh handoff tag=<task-slug>`) builds the iPhone app (Demo configuration with the
   DEBUG developer surface, bundle `dev.cmux.mobile.<task-slug>`, home-screen name
   "cmux <task-slug>", the tag's cloud build space `dev:<task-slug>` like its Mac's, an unsigned device app) plus the simulator check: signed in with the
   agent account's session (from your Mac, `--sign-in agent`), relaunched with no credentials and
   signed in again from its own session, with screenshots and a recording. Rerunning resumes the saved jobs.
2. Installs the tagged Mac app at the tag's path and starts it in the background (`open -g`,
   never frontmost), signed in to the `personal` account.
3. On every connected, paired iPhone of this Mac's person (a new phone plugged in by USB is
   registered; a phone this Mac does not know that it reaches only over Wi-Fi, such as a
   teammate's test phone, is skipped and reported; `--device-id` names one): signs a copy with this Mac's
   Apple Development identity and a development profile that names the phone, installs it through
   the sanctioned install, and launches it signed in with the `personal` profile and the
   tagged Mac named to focus (`CMUX_MOBILE_FOCUS_MAC`, a device id). The tagged Mac's dev auto-approve
   allows its own tag's phone (no Allow prompt, no seed, no code).
4. Proves each phone with the app's DEBUG readiness receipt (a fresh nonce per launch): in the tagged
   Mac's build space (`review_mac.py space`; another space fails at once), signed in, paired and linked with this tag's Mac, which lists the phone as paired and connected; then a
   credential-free relaunch (the person's own cold launch) comes back signed in and linked; then a
   relay-only relaunch links via TURN; then the Mac app quits as the person quits it and starts
   again, and each phone links to it again. Each verdict names the link's path.
5. Prints the report, in the root "Finishing a task" format:

```text
Dev build:  http://127.0.0.1:17320/<task-slug>   (fleet job <id>, published to HQ, head <sha>)
iPhone app: Linux build pool, iOS SDK 27.2 (Xcode 27.2 (<build>), built in <n> s)
Simulator:  not run: the iPhone app came from the Linux build pool, which has no simulator check (...)
```

With `--mac-build`, or after a fallback, those two lines are:

```text
iPhone app: fleet Mac step <step> (handoff mode), iOS SDK <sdk> (FALLBACK: <why the Linux build was not used>)
Simulator:  fleet simulator (<worker>, <device>), signed in (agent account), restored after a credential-free relaunch: <evidence dir> (...)
iPhone:     <name> (<model>, <udid>): installed, signed in (auto_login), paired and linked with <Mac> over WireGuard, direct LAN; ...; relay-only relaunch (TURN only, as a phone away from home): signed in (restored), paired and linked with <Mac> over WireGuard, via TURN; after the Mac app relaunched: signed in (restored), paired and linked with <Mac> over WireGuard, direct LAN
```

A phone line that says `BLOCKED: <reason>; retry: <command>` is a blocker to report as it is.
Never install the app with raw `devicectl`, skip a phone, or replace the phone with the simulator.

What it needs:

- iPhone connections on in the person's cmux-next (Settings > Mobile > Allow iPhone connections,
  `mobile.allowIPhoneConnections`). The setting lives in the shared `~/.config/cmux-next/cmux-next.json`
  that every build reads, so a fresh tag starts with the person's choice. Only the person turns it
  on; when it is off, `review.sh` reports that as the blocker.
- The `personal` profile in `~/.secrets/cmuxterm-dev.env` and `~/.config/cmux-next/dev-account` naming
  it, so the tagged Mac signs in to the same account as the phone (`scripts/setup-team-dev.sh`).
- This Mac set up to sign: an Apple Development identity of the team and a development profile
  for each bundle (the app and its two notification extensions) that names each phone; the team
  wildcard profile covers all three. `scripts/setup-device-signing.sh` checks all of it (read only)
  and prints each fix; `--fix` makes what is missing, asking first
  ([docs/ios-iterate.md](../docs/ios-iterate.md#phone-builds-one-time-setup)). A phone no profile
  names gets a `BLOCKED: signing failed` line. The phone needs Developer Mode, to be unlocked, and
  to trust this Mac. No Tailscale.
- A simulator worker for the simulator step. It needs no agent account file: the step reads a
  session signed in for it alone with `scripts/lib/fleet-signin-session.sh`.

Its scripts: `scripts/review.sh` (the command), `scripts/sign_device_app.py` (local signing),
`scripts/setup-device-signing.sh` (this Mac's signing setup, `setup_device_signing.py`),
`scripts/review_mac.py` (the tagged Mac over its control socket), `scripts/handoff_receipt.py`
(the receipt check), `CmuxMobileKit/Sources/CmuxMobileShell/DogfoodReadiness.swift` (the DEBUG
receipt). Their Linux tests: `python3 ios/tests/test_cnx_review.py`.

## Terminal on iPhone

- **What ships (2026-12-04):** the app was reset to its 2026-11-22 state (#73277), which has no
  projecting session: the phone claims its grid for every terminal it shows (Fit to Phone, Leo's
  2026-11-30 call, #69185), and the Mac pane takes the phone's grid while the page is on screen.
  The projection below is not in the app; the crate and its harness stay.
- **Projection** ([#49901](https://github.com/manaflow-ai/cmux/pull/49901), not shipped now): the
  phone re-wraps the Mac's terminal text at its own width, and the Mac pane keeps its grid. The phone
  claims a size only for the exception, a full-screen app on the alternate screen, and releases it
  when the app exits. Settings → Terminal → Fit to Phone (off by default) keeps the old resize, and the
  terminal page's menu toggles it per program. It was the default because its cell-by-cell parity
  harness is green in CI ("cargo test (terminal projection parity)", `cmux-next-terminal.yml`). The logic
  is Rust (the `cmux-terminal-projection` crate); Swift is glue. Size claims:
  [PROTOCOL.md](PROTOCOL.md), "Terminal size claims".
- **Lean agent-CLI view** ([#44052](https://github.com/manaflow-ai/cmux/pull/44052), off by default,
  Settings → Transport → Agent CLI Screen Changes): the Mac sends an agent CLI's changed cells, and
  the phone draws them in its own terminal. A frame it can't draw falls back to the byte stream. Its
  proofs (parity, fuzz, pixel diff, old viewers) and the pixel matrix
  ([#45266](https://github.com/manaflow-ai/cmux/pull/45266)) stay green with any change to either side.
- **Scrollback window** ([#43189](https://github.com/manaflow-ai/cmux/pull/43189)): the Mac keeps the
  scrollback, and the phone holds a window of it.

## Landing an iOS PR

An iOS PR lands like any other `feat-cmux-next` PR: green CI and a review SHIP at the exact head. Nobody
waits on Aziz or tells him after (Leo, 2026-11-23: "i already told interim-coord: do not hold. if you can
argue for it strongly, then just merge it. we do not hold on people and arbitrary things and blockers than
can be solved. ever."; "you dont have to keep telling aziz"). His reviews are welcome as follow-ups.

land-judge still asks a PR that changes iOS UI code for its case, one of these lines in the body:

- `Merge-case: <why it should merge now>` (at least 8 words), the usual route.
- `iOS-hold: strict fix` with a one-paragraph `## ELI5` section (at most 120 words).
- `iOS-hold: proven` with a test that fails without the change, the flow working in a simulator or on a
  device, a `## Implications` section, and a review SHIP at the head that confirms them.

A change that flips a default stays with Leo. Docs (`*.md`) and `cmux-next-ios/verify/` need no case.
