# Workspaces volatility bench

The Workspaces list under the churn of many coding agents working at once: status lines and titles
changing, turns ending, rows asking for the person (Needs You) and being answered, workspaces opening
and closing, rows moving between groups and being reordered on the Mac. While the list churns, the
bench parks the reader mid-list, scrolls, flings both ways, folds and opens groups, and a real finger
holds the list and flings it. It measures every display frame.

DEBUG builds only. Nothing here calls a model, signs in or reaches a Mac: the replayed Mac lives in the
app, and the realism run uses the stress-mock fleet's own mock rows.

| Piece | Where |
| --- | --- |
| Replayed Mac: deterministic event stream per profile, row count and seed | `CmuxMobileKit/Sources/CmuxMobileModel/WorkspacesVolatility.swift` |
| Rig: feeds the store, drives the list, measures each frame, writes the JSON | `CmuxMobileKit/Sources/CmuxMobileShell/WorkspacesVolatilityRig.swift` |
| List hooks (DEBUG): applies, structure, held reorders, value redraws, shown rows | `ListApplyProbe.swift`, `WorkspacesCollection.swift` |
| UI test: one case per profile and size, the finger phase, the result | `UITests/WorkspacesVolatilityUITests.swift` |
| Stream tests: same seed same stream, rates hold, the list stays a valid sidebar | `CmuxMobileKit/Tests/CmuxMobileModelTests/WorkspacesVolatilityTests.swift` |
| Table and HTML summary | `verify/volatility/summarize.py` |

## Profiles

Each tick is 1/20 s. A fractional rate carries over, so a minute holds exactly `rate x 60` of each event
(the stream tests check it). Value events (`title`, `start`) are written in place (`updateWorkspaces`); a
tick with a structure event publishes the Mac's whole list in sidebar order (`replaceWorkspaces`), as a
tree publish lands.

| Event | What the Mac does | Steady /s | Heavy /s | Burst /s |
| --- | --- | ---: | ---: | ---: |
| `title` | a running agent's status line changes (same height) | 40 | 100 | 126 |
| `start` | a turn starts on an idle or done row (a bare row grows a status line) | 0.85 | 1.55 | 8 |
| `done` | a turn ends: done, the row moves to the top of its group (`moves_to_top`) | 0.85 | 1.75 | 20 |
| `needsYou` | a turn ends asking the person: Needs You, moved to the top too | 0.15 | 0.75 | 4 |
| `answer` | a Needs You row is answered: working again | 0.15 | 0.75 | 4 |
| `create` | a new workspace at the top of the sidebar | | 0.2 | 12 |
| `close` | a workspace closes (never a running agent's) | | 0.2 | 12 |
| `groupMove` | a workspace moves to the top of another group | | 0.1 | 6 |
| `reorder` | the person drags a workspace to another place on the Mac | | 0.2 | 8 |
| total | | 42 | 105.5 | 200 |
| running agents at the start | | 40 | 100 | 160 |

Where the rates come from:

- **Status lines, about one change a second per running agent.** A Codex or Claude turn redraws its
  status line (spinner text, task title) one to three times a second; the Mac coalesces them to about
  one row change a second per agent.
- **Turns ending.** The stress-mock Mac rig's live run ended about one turn a second with 12 to 22 busy
  agents (steady); its seeder default is 2 turns a second at 80 active agents (heavy: 2.5 at 100). The
  phone's stress-mock fleet sends 15% of turns to "waiting" (Needs You); heavy doubles that to 30%.
- **The Mac sidebar.** A notified workspace moves to the top of its group (`moves_to_top`, on by
  default in `cmux-design-core` `attention.rs`); new workspaces go to the top. One row in five is loose,
  the rest in 8 groups, so groups and loose rows interleave as on a real sidebar.
- **Burst** is the research prototype's 200 changes a second: 70% values, 15% moves, 7% creates, 5%
  closes, 3% group moves, with Needs You coming and going, balanced so the number of running agents
  holds.

Sizes: 545 workspaces (the Workspaces benchmark's size) and 5,000.

**Realism run** (`testStressMock500`): the stress-mock fleet (`CMUX_MOBILE_STRESS_MOCK=500`, 8 turn changes
a second, `StressMockFleet`) drives the store instead of the replay; the rig measures the same way. It
needs a build that has `StressMockFleet` (#73936); without it the case ends with
`error: no stress-mock rows` and the summary says so.

## The run

About 40 s per case, all on its own once the app is up (the UI test does not query the app while a
phase is measured; it waits on the rig's Darwin notifications `dev.cmux.mobile.volatility.<phase>`):

| Phase | Measured | What |
| --- | --- | --- |
| rest | no | 1.5 s, nothing written: every row on screen must match the store (`sanity.restMismatches`, checks the check) |
| warm | no | 2 s with the feed on |
| parked | yes | the reader jumped to mid-list, still, 8 s |
| scroll-down | yes | a steady 900 pt/s for 4 s |
| fling-down, fling-up | yes | 5,000 pt/s coasting at UIScrollView's normal rate, in time (a slow frame moves the list as far as a fling would have gone by then) |
| parked-2 | yes | 3 s still |
| to-top | yes | from 85 % down the list, a tap on the status bar as UIKit handles it (the delegate's `scrollViewShouldScrollToTop`, then the system's animated scroll), until the list rests at its top (3 s at most) |
| fold | yes | the group just above the reader and the one just below fold (phone-only fold), 2.5 s, then open, 2.5 s |
| hold | yes | the UI test's finger on the list, 4 s still |
| finger-fling | yes | three fast swipes up, three down, a slow drag |

## Metrics and targets

Targets come from the Workspaces list end state (section 13) and `docs/infinite-lists.md`. Each result
lists every target with its value and pass (`null` for report-only rows). The UI test fails only when the
bench did not run to its end: targets are measured, not gated, until the list meets them.

| Metric | Target | How |
| --- | --- | --- |
| Stale frames | 0 | Each frame, every row cell on screen: what it last drew (title, branch, folder, tabs, status, unread, time, icon, color) against the store's row. One frame of grace for a write that lands mid-frame. |
| Placeholder frames | 0 | A row cell on screen drawn without its value. |
| Order accuracy | 0 frames off | The rows on screen below Needs You in the Mac's sidebar order as the store has it now, every one still on the Mac (one frame of grace), Mac by Mac. Frames off while the list moves (reorders held until rest) are reported apart. The stress mock's rows carry no Mac order (they sort newest first), so it has no order samples. |
| Viewport drift, parked | 0 frames over 0.5 pt | The reader (the first row half below the top) must stay put on screen while nothing scrolls. When the reader itself leaves (into Needs You, a reorder up), the rows after it that kept their order among its neighbours, three above and three below, are followed, as the list does; a frame's shift is the least of theirs (a one-place swap of the reader and the next row is a tie the list settles by keeping the row the Mac did not move). |
| Viewport drift, scrolling | 0 frames over 0.5 pt | The same anchor must move exactly by the scroll step (the rig's own step, the finger's pan) and nothing else. |
| Receive to display | next frame (p50, p99) | From the write to the frame that shows a changed row on screen (`targetTimestamp`). |
| Structure changes shown without animation | 0 (Reduce Motion apart) | Each structure apply on screen, animated or not. Under Reduce Motion they are counted apart. Apply passes that held a reorder while the list moved (the order shown later, at rest) are counted as `heldWhileMoving`. |
| Value changes animated | 0 | Row redraws inside a UIKit animation, plus frames where a cell's layer carries an animation outside an animated structure apply. |
| Hitches scrolling and flinging | 0 ms/s | Frame intervals over 1.5 frames (as `verify/feedperf/summarize.py`), the late time per second, in the moving phases (scroll, flings, to-top, finger). |
| Hitches, dropped frames, worst frame | 0, 0, <= 1.5 frames | The same frame intervals over every measured phase, parked and folding too. XCTest's own `XCTOSSignpostMetric.scrollingAndDecelerationMetric` (the render server's hitch ratio, which a main-thread display link cannot see) is measured around the real flings and kept in the result bundle. |
| Rows snapped, resized, popped, vanished | 0 each | `ListMotionAudit`, every frame, every row cell on screen as the render draws it (presentation layers). A *snap*: a row moved against the rows around it (the frame's median motion, a scroll or the reader kept in place, taken out) by over 4 pt in one frame from rest, with no animation of its own (16 pt with one: an ease-in-out slide of a whole screen changes its step by at most 11 pt a frame). A *resize*: a row's drawn height changed by over 2 pt in a frame with no bounds animation. A *pop*: a row appeared inside the screen, not past an edge the list's motion brought it in from, fully opaque with no fade. A *vanish*: a row inside the screen gone the next frame with no copy drawing it out (`ListApplyProbe.onLeaving`) and no animated apply UIKit runs. Frames after a hitch, a jump the rig made or an inset change are not judged. The first examples of each phase are in `total.motion.examples`. |
| Main-thread time by step | report | `stepMsPerS` and `stepMaxMs` per phase: the list's named steps (`ws.inbox`, `ws.model`, `ws.cell`, `ws.plan`, `ws.ls.*`), the store's writes (`store.write`) and the run loop's whole busy time (`main.busy`, SwiftUI and Core Animation's commits included). |
| Main ms per apply | p99 under one frame | Each apply pass's main-thread time. Applies per second reported. |
| Memory | growth <= 15% over the run; max reported | `phys_footprint` once a second. |
| Disk reads, disk writes, CPU | report | `proc_pid_rusage` per phase. |
| Harness cost | report | The rig's own main-thread ms per second (its per-frame checks, its bookkeeping per write; not the store write, which is the app's), `rigMsPerS` per phase. |

Not measured yet (end state section 13): sync-read time and prefetch hit rate, which need the store work
those steps build.

## Gate

Every target with a pass value is a gate: `verify/volatility/gate.py EVIDENCE_DIR` reads each case's
`VOLATILITY <case> <json>` line and fails on any miss, naming it (report-only rows never fail). The
UI test fails on the same misses when its runner has `CMUX_MOBILE_VOLATILITY_GATE=1`
(`TEST_RUNNER_CMUX_MOBILE_VOLATILITY_GATE=1` in the `xcodebuild` environment). CI:
`.github/workflows/cmux-next-ios-volatility.yml` on every pull request and push that changes the
Workspaces list or the bench, on an iPhone 17 Pro simulator: `WorkspacesVolatilityUITests` (40, 545,
5,000 and 10,000 workspaces, steady, heavy, burst and the stress mock) and burst-545 in dark, at an
accessibility text size and with every other group folded (`WorkspacesVolatilityDarkUITests`,
`...LargeTextUITests`, `...FoldedUITests`). Hitches depend on the host, so it is not a required check.

On an iPhone: install the tagged Demo build (`cmux-next-ios/scripts/review.sh --tag TAG`), then
`verify/volatility/device.sh --tag TAG [--device UDID] CASE...` launches the rig with the case's
environment over `devicectl` (no UI test: the finger phases are skipped) and copies each result back.

## Run it

Correctness, from any checkout (frame timing from a shared, busy Mac is not a result):

```bash
scripts/ios-live/ios-live test --ref SHA test only=CmuxMobileModelTests/WorkspacesVolatilityTests \
  ui=WorkspacesVolatilityUITests/testSteady545 device=iPhone,17,Pro video
```

All cases: `ui=WorkspacesVolatilityUITests`. Reduce Motion: add `reducemotion=1`. Timing: run the suite on a
quiet Mac (nothing else building or testing), with `video`; `cmux-next-ios-sim.sh test ui=... config=demo
device=iPhone,17,Pro video` is the step the 2026-12-04 baseline ran.

A list change runs under the same harness. The live-structure prototype (DEV `workspaces.liveStructure`,
`CMUX_MOBILE_LIST_LIVE_STRUCTURE=1`) has its own suite, `WorkspacesVolatilityLiveStructureUITests`: the same
cases with the switch on, named `<case>-ls`, so `ui=WorkspacesVolatilityUITests,WorkspacesVolatilityLiveStructureUITests`
measures off and on in one run, and summarize.py lists them side by side. Any other switch the app reads from
its environment passes through the test runner (`TEST_RUNNER_<NAME>=...` in the `xcodebuild test`
environment; the UI test forwards `CMUX_MOBILE_LIST_LIVE_STRUCTURE`). Run base and head on the same Mac in
the same session.

By hand, on a booted simulator: launch the app with `CMUX_MOBILE_MOCK_AUTH=1
CMUX_MOBILE_LIST_VOLATILITY=steady|heavy|burst|stress-mock CMUX_MOBILE_LIST_COUNT=545
CMUX_MOBILE_LIST_EXIT_WHEN_DONE=1`; the result is in the app's `Library/Caches/volatility.json` and the
log line `VOLATILITY result`.

Summarize one run, or base and head side by side:

```bash
python3 cmux-next-ios/verify/volatility/summarize.py base=artifacts/ios-live-test/ID1 head=artifacts/ios-live-test/ID2 \
  --html volatility.html --video steady-545=PATH/ui-video-small.mp4
```
