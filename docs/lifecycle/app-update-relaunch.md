# Lifecycle flow: app update and relaunch (NIGHTLY)

Part 6 of the lifecycle-flows audit. Leo (2026-11-30 02:12Z): "there's prob a lot more lifecycle flows we need to
audit and just have down pat for everybody".

## The path

| # | Step | What it should look like | Code |
|---|------|--------------------------|------|
| 1 | NIGHTLY feed has a newer build | Update found with no prompt; download starts in the background | `CmuxNextUpdater` |
| 2 | Install moment | Starts within 1 s of no modal, sheet, open menu or IME composition being up; Update When Idle also waits for idle input and no unsent draft | `UpdateRelaunchMoment.swift`, cmux-window-rules `update_idle` |
| 3 | Quit and relaunch | App quits and reopens the installed build; a declined quit backs off | `InstalledBuildRelaunch.swift`, `UpdateRelaunchBehind.swift` |
| 4 | First frame | The cached last frame shows at once, and the second frame does not replace it when the saved front window settles on the same workspace and page (cmux#67067) | `WindowRules+LaunchKeep.swift` |
| 5 | Last layout restored | Every window, workspace, split, tab, sidebar group, browser page with scroll, chat scroll position | `PreviousLaunchRestorer.swift`, `MultiWindowRestoreTests` |
| 6 | Focus | The window and pane that had focus get it back | `UpdateRelaunchFocus.swift` |
| 7 | Settings applied at once | Values set before the update are in effect on the first frame, with no extra relaunch | `CmuxNextSettings` |
| 8 | Agent turns carry over | A running agent turn continues across the relaunch | `AgentPaneRelaunchWake.swift` |

## Walk on both profiles

- Fresh profile: `cmux app try` on a fleet Mac with an empty `ACPMUX_HOME`, install the previous NIGHTLY, then update.
- Existing profile: the same, starting from a profile that has 3 windows, splits, browser tabs and changed settings.

Record each step that is slow, wrong, unclear or off-style here, with a screenshot.

| Step | Fresh | Existing | Bug | PR |
|------|-------|----------|-----|----|
| (walk pending) | | | | |

## Journey test

`UpdateRelaunchJourneyTests` (CmuxNextAppTests) covers steps 5 to 7 in one run, on a real same-tree daemon that outlives
the app, the way an update's relaunch finds it:

- **Session 1:** the person changes `appearance.inactiveWindowDim` and `ui.animationSpeed`. They lay out two windows,
  each with a split. They focus the older pane of the second window, which stays in front. The quit path's flush runs.
- **Session 2** reads the settings file before the first window, as `AppDelegate` does. It then asserts:
  - every window comes back at its frame, on its workspace, with the same split tree and tabs;
  - the same window is in front, and every window has the same pane focused;
  - the values read when the first window's content appeared are the changed ones.

Run it with:

```
cmux-ci run --class light --script scripts/ci/package-test-lane.sh --ref SHA \
  --arg=suite --arg=Packages/macOS/CmuxNext --arg=CmuxNextAppTests.UpdateRelaunchJourneyTests
```

The real Sparkle install, quit and relaunch (steps 1 to 4) is covered by the walk above, not by this test.

Related open work: cmux#67067 (cached first frame kept), cmux#69002 (perf relaunch bench keeps its daemon).
