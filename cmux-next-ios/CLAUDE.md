# cmux-next iPhone app: agent notes

For work under `cmux-next-ios/`, the NEXT iPhone app. The root [CLAUDE.md](../CLAUDE.md) still applies.
`ios/` is the retired classic app: don't change or install it. iOS is Aziz's area (`azooz2003-bit`).

Maintainers: team-specific workflow notes live in the maintainers' private docs.

## See your change: edit to visible

Nothing builds or boots a simulator on the person's Mac (root rule). Pick the fastest route that
covers your change. Start with [docs/ios-iterate.md](../docs/ios-iterate.md) (take a slot, `swift`/`swap`, `test`).

| Route | Edit to visible | Use it for |
|---|---|---|
| Swift live code, `scripts/ios-live/ios-live swift` | ~2 s on host, 5 s remote | Function and SwiftUI `body` edits, no rebuild or relaunch (DEBUG simulator only). Refuses `some View` type changes; use `swap` for those |
| Always-on simulator, `scripts/ios-live/ios-live swap` | ~16 s | Any change from any checkout, warm-rebuilt and relaunched. Run `ios-live lease take` first; `shot`, `tree`, `status`, `log` need no lease. See `scripts/ios-live/README.md` |
| Proof run on slot Mac: `ios-live test test only=... ui=... video` | run time only, no fleet queue | Same `cmux-next-ios-sim.sh` modes (`test`, `shots`, `build`) with warm DerivedData; evidence in `artifacts/ios-live-test/ID/`. Default shard runner for `cmux ios verify` |
| Step at a SHA (scripts, workflows): `scripts/ci/ios-sim-run --ref SHA --arg MODE ...` (`cmux-ci run` flags) | run time on slot; fleet queue only if all slots busy | `test`, `shots`, `build` go to a slot; other modes, pinned hosts, and sign-in steps go to the fleet |
| Fleet simulator step: `cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh ...` | fleet queue + run | Modes slots do not take (`pair-e2e`, `bench`, `clips`, `release-build`, pinned hosts); modes are in the script header |

What CI runs on a `feat-cmux-next` PR:

- Kit tests (`cmux-next-ios-kit.yml`, ~17 min): run without labels on PRs touching `cmux-next-ios/**` or
  a CmuxMobileKit dependency. `scripts/ci/ios_runner_pool.py` picks an owned Mac (fork PRs use Blacksmith).
  Passing trees are skipped (same-tree reuse). Instant-list bench steps are advisory (warn-only).
- App Review gate (`ios-review-gate.yml`): skipped on PRs unless labeled `full-ci`; runs on `feat-cmux-next` push.
- `ios-e2e.yml`: tailnet jobs skip on PRs unless `IOS_E2E_PR_TAILNET=true`; runnable via dispatch.
- `billing.yml`: StoreKit lane runs on a Mac when touching `Packages/iOS/CmuxMobileBilling/**` or app billing files.
- Most own-branch Linux jobs use `cmux-linux` (fork PRs use `ubuntu-24.04`); a few (e.g., kit `runner`) still pick from `RUNNER_POOLS`.

## Prove an iOS fix: FlowSuite and `cmux ios verify`

iOS testing notes live in-repo as runnable checks: [FlowSuite/](FlowSuite/README.md) (`flows.json`: flows,
tests, and paths), [FlowSuite/CHECKLIST.md](FlowSuite/CHECKLIST.md) (manual checks and why), and
[FlowSuite/REGRESSIONS-2026-11.md](FlowSuite/REGRESSIONS-2026-11.md). No other checkout is needed.

1. **Run it on the pushed head.** `cmux ios verify` (or `--pr N`; `--plan` lists flows without running).
   It merges the moved base, runs affected flows on fleet simulators, diffs screenshots against the last
   passing proof on base, and posts the proof `cmux/ios-fast` reads. Without fleet access, run
   `python3 -I cmux-next-ios/FlowSuite/select_flows.py --base origin/feat-cmux-next --sim-args` and run
   `scripts/ci/cmux-next-ios-sim.sh test only=... ui=... video` for each printed line.
2. **Inspect screenshots yourself.** A green proof is not "fixed". Check before/after frames in
   `artifacts/ios-sim/evidence.zip` (or the proof comment) and embed cropped before (base) and after
   screenshots in the PR body. A screen exceeding the diff threshold fails proof unless the body includes
   `Visual-change: <screen>: <why>`.
3. **Every iOS regression fix adds a flow in the same PR.** Add a UI test that fails on the broken build
   (saving a frame of the bad state), a `FlowSuite/flows/<id>.json` with `"source": "regression:N"`, and
   a FlowSuite table row. `select_flows.py --check` (in `test_select_flows.py`) enforces flow/suite integrity
   so future PRs touching those paths run the flow automatically.
4. **Check what the phone runs, not what the source says.** A merge is not in anyone's hand until a
   TestFlight `cmux INTERNAL` build carries the merge commit ([TESTING-ON-YOUR-IPHONE.md](TESTING-ON-YOUR-IPHONE.md)).
   Report that build number when announcing a fix is out.

## Menus that hold still

Rebuilding an open menu shifts rows under the finger and drops taps. SwiftUI rebuilds `Menu`, `.contextMenu`,
and bar item content on every body evaluation of the declaring view, and re-hosts `.toolbar` items regardless
of `Equatable`. For every menu:

- **Its declaring view reads no live state** (`store.workspaces`, `store.workspace(id:)`,
  `WorkspaceTabsSource.workspace`, agent status, chat turns, clocks, connection state). Read menu data via
  `MenuSnapshotHost` (`Packages/iOS/CmuxMobileSupport/.../MenuSnapshot.swift`): the host re-runs behind the
  menu and emits a new model only when listed items change (`same:` can ignore churning order; `setPresented`
  holds it still while a custom panel is open). Declare toolbars inside the host content
  (`.background { MenuSnapshotHost(...) { model, _ in Color.clear.toolbar { ... } } }`).
- **Inside a view that must re-run** (grid reading tabs, composer reading draft), extract the menu into its
  own view taking plain values and kept objects (`MenuActions` in `@State`), never closures, so SwiftUI skips it.
- **Prove it.** Place `MenuBuildProbe.built("name")` (DEBUG) in menu content and add a kit test publishing
  unrelated churn expecting zero rebuilds (`WorkspacePagesMenusStillTests`, `ComposeMenuStableTests`,
  `ChatMenusStillTests`; covered by FlowSuite `menus-hold-still`).

UIKit menus built in a provider at press time (`UIContextMenuInteraction`, `UIDeferredMenuElement.uncached`)
are fine; never reassign a shown button's `.menu` on a live update. A menu whose own rows can change
while it is open (the composer's model picker) takes `StillMenuButton`: SwiftUI's `Menu` has no open state to hold it by.
Its menu is built at the press only, so its kit test checks that the button stays the same one under churn.

## An iPhone dev build to hand over: review.sh, only

When a task needs an iPhone build in the person's hands, run the [hand-off](#hand-off-command) from the
task's worktree on the Mac the phone is attached to:

```bash
cmux-next-ios/scripts/review.sh --tag <task-slug>
```

It installs the task's tagged app (`dev.cmux.mobile.<task-slug>`, "cmux <task-slug>") on every connected
iPhone, signed in and paired with the same-tag Mac build. Never hand over a shared untagged app (`try.sh` /
"cmux Dev" `dev.cmux.mobile.dev` was removed; `ios/scripts/reload.sh` builds the retired classic app).
A Mac refusing local builds (`sim-lease`) is no reason to bypass this: `review.sh` builds on the fleet.
See [TESTING-ON-YOUR-IPHONE.md](TESTING-ON-YOUR-IPHONE.md) for all device install routes (including
`cmux INTERNAL` and iPhone YOLO).

## Developer switches: two variants in one build

When two lanes implement alternatives, one DEBUG/Demo build carries both behind a runtime switch stored as a
String in `UserDefaults.standard` under `devswitch.<name>` (dotted, e.g. `tabs.history`). Read with
`@AppStorage("devswitch.<name>")`, treating missing/unknown values as default. Add a switch in its own file
`CmuxMobileKit/Sources/CmuxMobileModel/DevSwitches/DevSwitch+<Name>.swift` and append `.name,` to
`DevSwitches/DevSwitchCatalog.swift` (uses the repo insertions merge driver). Toggle live without navigating
via Settings > Developer > Switches, `cmux-dev://switch?name=NAME&value=VALUE` (`&reset=1` or `?reset=1` for
all), or `scripts/switch.sh [--tag TAG] [--sim UDID | --device UDID] list | get NAME | set NAME VALUE | reset [NAME]`.
Builds without the Developer page ignore the link and clear stored switches at launch.

## Hand-off command

This is the ["Finishing a task"](../skills/cmux-dev-workflow/references/finishing-a-task.md) hand-off for the
iPhone app. Report any failure as the phone's blocker. From one command at the pushed head, it leaves the
task's build on every connected iPhone, signed in and paired with the same-tag Mac build:

```bash
cmux-next-ios/scripts/review.sh --tag <task-slug> [--target-worker <simulator worker>] [--manual-pairing | --approve-first | --no-auth] [--backend dev|tag-stack|<origin>]
```

Add `--urgent` only when the person is actively waiting on the phone (prioritizes iPhone simulator and Mac
build queues, logged with reason; not for routine end-of-task runs). A step failing because no sign-in
session arrived from this Mac retries once automatically.

**Backend.** Both apps use the tag's own backend stack by default: `review.sh` runs
`scripts/cmux-next/cloud-dev-stack.sh up --tag <task-slug>` beside the builds, giving the Mac app the tailnet
origin (`backend.json`) and the phone the public origin (`https://api.s<N>.wdev.cmux.dev`, behind the
authenticating gateway; readiness receipt must name the stack's mobile Worker). If all public slots are busy,
the phone uses the tailnet origin (`Backend:` says "tailnet only"). Failed `up` falls back to shared dev
Workers with the reason on `Backend:`. `--backend dev` uses shared dev Workers; `--backend tag-stack` reuses
the existing stack without `up`. Threat model & allowlist: [SECURITY.md](SECURITY.md), "A tag's own Cloud backend".

Default mode is required for every dev hand-off: signed in with `personal`, paired with the same-tag Mac,
and still both after credential-free app relaunch and Mac restart (exercising production Keychain persistence
without `CMUX_MOBILE_STACK_*`). Alternate flags test other paths and are never the hand-off:

| Flag | The phone | The proof | Its report line |
| --- | --- | --- | --- |
| (none) | signed in, paired with tagged Mac (dev auto-approve; focuses named Mac) | signed in, paired, linked; persists across credential-free relaunch, relay-only (TURN) relaunch, and Mac restart | `installed, signed in (auto_login), paired and linked with <Mac> over WireGuard, direct LAN; ...; relay-only relaunch (TURN only, as a phone away from home): ... via TURN; ...` |
| `--manual-pairing` | signed in; no Mac named (person pairs manually) | signed in across credential-free relaunch; no pairing/Mac-restart checks | `installed, signed in (auto_login); credential-free relaunch: signed in (restored); pairing left to you (--manual-pairing)` |
| `--approve-first` | signed in; tagged Mac runs with `CMUX_NEXT_IPHONE_APPROVE_FIRST=1` (disables dev auto-approve, shows Allow prompt) | phone picks tagged Mac; Mac shows request/prompt (`review_mac.py allow-state`); Allow pairs it (`CNX_REVIEW_ALLOW_TIMEOUT`, 600 s); credential-free relaunch stays linked; already-paired phone reports "not asked" | `installed, signed in (auto_login), asked the tagged Mac “<Mac>” (cmux DEV <tag>), which showed “Allow …”; allowed on the Mac (--approve-first); credential-free relaunch: ...` (or unattended timeout message) |
| `--no-auth` | no credentials, no Mac named; clears session with DEBUG-only `CMUX_MOBILE_CLEAR_AUTH=1` | receipt shows signed out (welcome screen), and plain relaunch stays signed out | `installed, not signed in (--no-auth): ...; relaunch: still signed out` |

A tagged dev Mac (DEBUG `com.cmuxterm.app.debug.<tag>`) auto-approves its own tag's iPhone app
(`dev.cmux.mobile.<tag>`) on the same account without prompting (another account/tag/machine still asks;
another dev tag asks NIGHTLY/release quietly in Settings > Mobile). `--approve-first` disables auto-approve
to test the prompt (unpair in Settings > Mobile first if already paired). In the readiness receipt,
`paired_macs` is only the focused Mac — only `linked: true` proves pairing. Rules and safety argument:
[SECURITY.md](SECURITY.md) "Dev auto-approve". `--no-auth` overrides pairing flags.

Every linked verdict names the route from the receipt's focused Mac (`transport`, `path`, `tailnet`;
`DogfoodReadiness.Route`): `over WireGuard, direct LAN`, `direct over the tailnet`, `direct over the internet`,
`via TURN`, or `via TURN over TLS`. WireGuard advertises every interface including Tailscale `100.64.0.0/10`.
The default relay-only relaunch sets `CMUX_MOBILE_DEV_RELAY_ONLY=1` so the Rust link skips direct paths and
proves TURN connectivity. `--forbid-tailnet` (any mode) fails if the link uses Tailscale.

Order of execution (exits non-zero if any phone fails or none is connected):

1. Builds at pushed head: tagged cmux NEXT Mac app (Tag Opener `http://127.0.0.1:17320/<task-slug>`) and,
   in one simulator step (`cmux-next-ios-sim.sh handoff tag=<task-slug>`), the iPhone Demo+DEBUG app
   (`dev.cmux.mobile.<task-slug>`, "cmux <task-slug>", cloud build space `dev:<task-slug>`, unsigned device
   app) plus simulator verification (`--sign-in agent`, credential-free relaunch, screenshots, recording).
   Rerunning resumes saved jobs.
2. Installs and starts the tagged Mac app in background (`open -g`, never frontmost) signed in to `personal`.
3. On each connected, paired iPhone of this Mac's person (USB phones auto-register; unknown Wi-Fi phones are
   skipped and reported; `--device-id` selects one): signs with local Apple Development identity + profile,
   installs via the sanctioned installer, and launches with `personal` and `CMUX_MOBILE_FOCUS_MAC`.
4. Verifies each phone via the DEBUG readiness receipt (fresh nonce per launch): in the tagged Mac's build
   space (`review_mac.py space`), signed in, paired, and linked with the Mac; persists across credential-free
   relaunch, relay-only (TURN) relaunch, and Mac quit/restart, reporting the link path each time.
5. Prints the report in the root "Finishing a task" format:

```text
Dev build:  http://127.0.0.1:17320/<task-slug>   (fleet job <id>, published to HQ, head <sha>)
Simulator:  fleet simulator (<worker>, <device>), signed in (agent account), restored after a credential-free relaunch: <evidence dir> (...)
iPhone:     <name> (<model>, <udid>): installed, signed in (auto_login), paired and linked with <Mac> over WireGuard, direct LAN; ...; relay-only relaunch (TURN only, as a phone away from home): signed in (restored), paired and linked with <Mac> over WireGuard, via TURN; after the Mac app relaunched: signed in (restored), paired and linked with <Mac> over WireGuard, direct LAN
```

Report `BLOCKED: <reason>; retry: <command>` lines as blockers. Never install with raw `devicectl`, skip a
phone, or substitute the simulator.

Prerequisites:

- Settings > Mobile > Allow iPhone connections (`mobile.allowIPhoneConnections` in `~/.config/cmux-next/cmux-next.json`).
  Only the person enables this; if off, `review.sh` reports it as a blocker.
- `personal` profile in `~/.secrets/cmuxterm-dev.env` (`scripts/setup-team-dev.sh`). `review.sh` passes
  `CMUX_DEV_AUTH_ACCOUNT` to the tagged Mac; no `~/.config/cmux-next/dev-account` file is needed.
- Local development profile covering the app + two notification extensions (team wildcard covers all three)
  naming each phone (unregistered phones report `BLOCKED: signing failed`). Phone needs Developer Mode,
  unlocked, trusting this Mac. No Tailscale required.
- A simulator worker (uses `scripts/lib/fleet-signin-session.sh`; no agent account file needed).

Scripts: `scripts/review.sh`, `scripts/sign_device_app.py`, `scripts/review_mac.py`,
`scripts/handoff_receipt.py`, `CmuxMobileKit/Sources/CmuxMobileShell/DogfoodReadiness.swift`.
Linux tests: `python3 ios/tests/test_cnx_review.py`, `python3 tests/test_ios_review_mac_build_space.py`.

## Terminal on iPhone

- **What ships:** the app has no projecting session; the phone claims its grid for every terminal it shows
  (Fit to Phone), and the Mac pane takes the phone's grid while on screen. The projection crate and harness stay.
- **Projection** (not shipped now): re-wraps Mac terminal text at phone width while keeping the Mac grid,
  claiming size only for full-screen alternate-screen apps (`cmux-terminal-projection` crate; Swift is glue;
  cell-by-cell parity in `cmux-next-terminal.yml`). Settings → Terminal → Fit to Phone toggles it. Size claims:
  [PROTOCOL.md](PROTOCOL.md), "Terminal size claims".
- **Lean agent-CLI view** (off by default, Settings → Transport → Agent CLI Screen Changes): Mac sends changed
  cells and falls back to byte stream on unsupported frames; parity, fuzz, pixel diff, old-viewer, and pixel
  matrix proofs must stay green.
- **Scrollback window:** the Mac keeps the scrollback and the phone holds a window of it.

## Landing an iOS PR

An iOS PR lands like any other `feat-cmux-next` PR: green CI and a review SHIP at exact head (do not hold
for Aziz or ping him after; his reviews are welcome as follow-ups).

`land-judge` still requires one case line in the PR body when changing iOS UI code:

- `Merge-case: <why it should merge now>` (at least 8 words), the usual route.
- `iOS-hold: strict fix` with a one-paragraph `## ELI5` section (at most 120 words).
- `iOS-hold: proven` with a test that fails without the change, the flow working in a simulator or on a
  device, a `## Implications` section, and a review SHIP at head confirming them.

Flipping a default stays with Leo. Docs (`*.md`) and `cmux-next-ios/verify/` need no case.
