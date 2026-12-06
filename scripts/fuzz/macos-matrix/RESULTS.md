# macOS matrix results

## Every release, 2026-12-04 (sweep.sh)

Build under test: nightly 4727772471501 (cmux NIGHTLY, notarized); upgrade suite from nightly 4648621833801. Suites
basics (fresh home), upgrade (the older build's data, then the bundle swapped) and fuzz (10 min, seed 1). Hosts:
aws-m4pro-6 (macOS 26.5.2), aws-m4pro-5, ultra2 (macOS 27.0), Tart 2.40.1, Cirrus Labs vanilla images pinned by
digest in images.json. A tag that boots a later point release is listed as "tag (boots)".

| Release | Boots (build) | Basics | Upgrade | Fuzz (fixed tour, canary) | Notes |
|---------|---------------|--------|---------|---------------------------|-------|
| 14.0 | 14.0 (23A339) | PASS; hook: daemon abort (Crash E). Dev build: PASS, hook PASS | PASS | PASS. Dev build: 1 crash (mute trap, fixed at cause), both canaries PASS | Crash E fixed at cause; proved with the dev build |
| 14.1 tag | 14.3 (23D56) | PASS | PASS | PASS | |
| 14.2 | - | - | - | - | no public image |
| 14.3 tag | 14.4 (23E214) | PASS | PASS | PASS | |
| 14.4.1 tag | 14.5 (23F79) | PASS (rerun) | PASS | PASS | |
| 14.5 | 14.5 (23F79) | PASS | PASS (updater off); first: FAIL new_launch | PASS | updater swapped the build (fixed at cause) |
| 14.6 tag | 14.7.4 (23H420) | PASS | PASS | PASS | |
| 14.6.1 | 14.6.1 (23G93) | PASS | PASS | PASS | |
| 14.7.6 | 14.7.6 (23H626) | PASS | PASS | FAIL canary end | ranker pick bug (fixed at cause) |
| 14.7.7 | 14.7.7 (23H723) | PASS | PASS | PASS | |
| 14.8 | 14.8 (23J21) | PASS | PASS | PASS | |
| 14.8.3 | 14.8.3 (23J220) | PASS | PASS | PASS | |
| 14.8.7 | 14.8.7 (23J520) | PASS | PASS | PASS | |
| 15.0 tag | 15.0.1 (24A348) | PASS | PASS (updater off); first: FAIL new_launch | PASS (updater off: 220 steps, both canaries); first: FAIL canary end | first run's shot: "Update Ready, nightly 4733687" card, title typed into the composer |
| 15.1 tag | 15.1.1 | PASS | FAIL (aws-m4pro-5); PASS (ultra2) | PASS | |
| 15.1.1 | 15.1.1 (24B91) | PASS | PASS | PASS | |
| 15.2 tag | 15.3.1 (24D70) | PASS | PASS (updater off); first: FAIL new_launch | PASS | updater swapped the build (fixed at cause) |
| 15.3.2 | 15.3.2 (24D81) | PASS | PASS (updater off); first: FAIL new_launch | PASS | updater swapped the build (fixed at cause) |
| 15.4 | 15.4 (24E248) | PASS | PASS | PASS | |
| 15.4.1 | 15.4.1 | PASS | PASS | PASS | |
| 15.5 | 15.5 | PASS | PASS | PASS | |
| 15.6 | 15.6 (24G84) | PASS | PASS (updater off); first: FAIL new_launch, SIGKILL Code Signature Invalid | PASS | updater swapped the build (fixed at cause) |
| 15.6.1 | 15.6.1 | PASS | PASS | PASS | |
| 15.7 | 15.7 | PASS | PASS | PASS | |
| 15.7.3 | 15.7.3 | PASS (upgrade run; basics boot lost to a third VM, fixed) | PASS | PASS | |
| 15.7.7 | 15.7.7 | PASS | PASS | PASS | |
| 26.0 | 26.0 | PASS | PASS | PASS | |
| 26.1 | 26.1 | PASS | PASS | PASS (tour); FAIL canary end (v3) | canary end: assumed the ranker pick bug (shot not checked) |
| 26.2 | 26.2 | PASS (rerun) | PASS | PASS | |
| 26.3 | 26.3 | PASS (rerun) | PASS | PASS (v3; first: input check, late Cmd+N, harness fixed) | |
| 26.4 | 26.4 | PASS (rerun) | PASS | PASS (v3); FAIL canary end (tour) | ranker pick bug (fixed at cause; shot checked) |
| 26.5 | 26.5 (25F71) | PASS (rerun) | PASS (updater off); first: quit hang, exit 137 | FAIL canary end (ranker pick bug, shot checked), hangs=0, 383 steps (updater off); v3: hangs=1 | hang flag not reproduced (see below) |
| 26.6.1 | 26.6.1 | PASS | PASS | PASS (v3); FAIL canary end (tour) | ranker pick bug (fixed at cause) |
| 26.6.2 | 26.6.2 | PASS (rerun) | PASS | PASS | |
| 27.0 | 27.0 (26A428) | PASS on rerun | PASS on rerun (first: quit, exit 137) | FAIL canary end | ranker pick bug (fixed at cause) |
| 27.2 | - | - | - | - | needs a macOS 27.2 host |

No crash and no main-thread hang over 2 s in any fuzz run (0 crash reports, 0 hang reports, 0 relaunches).
"Fuzz" is the run with the fixed tour and the palette canary (sweep work-v2, plus work-tour for 26.x). For 26.1 to
26.6.2 both runs are listed: the tour sweep and the v3 rerun on aws-m4pro-9 (2026-12-04). A canary-end failure is
expected with the nightly under test until it has the ranker fix. 26.4, 26.5 and 26.6.1 ran only 93 to 121 steps
in v3 (a loaded host), against 250 to 450 elsewhere.

Renders (render_diff.py over every tour shot): within each major, 0 surfaces differ on 14 and 15; on 26 the only
two flags are 0-byte shots (a capture that failed, not a frame). Across majors every surface differs by about the
same amount (wallpaper, Dock, and the tour's own state); no surface is blank on any release.

### Mute a conversation: always refused; a DEV build traps (fixed at cause)

- Found by the fuzz with the PR's dev build (macos-fuzz-v2, DEV, assertions on) on 14.0 (23A339), seed 1, step 282
  (`home.muteConversation`): SIGTRAP in `HomeComposeRules.call` > `HomeGroupActionsRules.group` >
  `HomeGroupActions.setMuted`, stderr `home rules op compose.group.muteGate: invalidRequest`. Not a 14.0 bug: every
  release takes the same path.
- Cause: aea92a576600 (cmux-agents-lander, 2026-12-01, "HomeGroupActions asks compose.group.* in Rust", #70404) sent
  `group.muteGate` the book, the conversation and `canMute`, but the Rust op (4dd9e98d2ef8, Leo, 2026-11-26, #57556)
  decodes it as `GateRequest`, which requires `change`. Every mute failed to decode: a release build answered
  "refused" and never muted; a DEV build trapped. The Rust test sent `"change": "rename"`, so it never saw it.
- Fix: `group.muteGate` decodes its own `MuteGateRequest` (no `change`). The test now sends the Swift request; it
  fails on the old code (`missing field change`) and passes after.

### Palette bug: a learned pick ran the wrong command for the full title (fixed at cause)

- The palette canary at the end of the fuzz ran no command on 14.7.6, 26.4, 26.5, 26.6.1 and 27.0: typing "New
  Workspace" and Return opened "New Workspace with Browser Profile" (shot: the profile chooser is open).
- Cause: learned picks are stored for the first 8 characters of the query ("new work"). After the fuzz picked the
  profile row twice, the lift put it above the row whose whole title is the query. The lift came with the Rust
  ranker, d2abf8b2ee4a (lawrencecchen, 2026-10-12).
- Fix: 6d11e1d0e9af. A query longer than the stored start that is another row's whole title keeps that row first;
  a pick for the whole short query ("new tab") still wins. `tests/learned_picks.rs` fails on the old ranker; the
  402-request TypeScript corpus is unchanged.

### Harness guards added this run

- Palette canary (5170b44b5823, f8a20fed8973): at start and end the fuzz runs "New Workspace" from the palette and
  checks the workspace count; no change fails the run ("harness="). A missing canary also fails.
- One-key chords: a key spec that is not modifiers plus one known key is refused before the run.
- Input check waits up to 10 s per keysym (8c047206164d): 26.3 failed only because Cmd+N landed after 2 s.
- sweep.sh claims stay until the run ends (d16ddd3d028e): a release ran twice on one host.
- vm.sh host-wide VM slots (79c0d66d99cd) and last-VM-out keychain relock (9387f59b604c): a third VM failed
  ("The number of VMs exceeds the system limit"), and a relock during another VM's boot could fail it.

### Harness bug: the build under test updated itself (fixed at cause)

- The harness launched cmux with only `CMUX_NEXT_SOCKET_MODE=automation`, so the NIGHTLY's updater ran. The first
  15.0 fuzz run's canary shot shows an "Update Ready, nightly 4733687" card: the updater had fetched a newer
  nightly mid-run. In the upgrade suite the older nightly could install it and relaunch without the automation
  socket: new_launch then "exited 0" (14.5, 15.0, 15.2, 15.3.2) or met a half-replaced bundle (15.6: SIGKILL
  "Code Signature Invalid" at `_dyld_start`). The 26.5 and 27.0 first-run quit hangs (exit 137) fit the same cause
  (an install on quit); not proved.
- Fix (13780ea056da): `fuzz.Guest` launches with `CMUX_DISABLE_AUTO_UPDATE=1` (the older nightly 4648621833801
  reads it too: the string is in its CmuxNextApp). basics and upgrade now end with a `same_build` step: the
  bundle's CFBundleVersion must still be the build under test (upgrade checks it only after its swap).
- Proof on aws-m4pro-6, 2026-12-05: upgrade and basics PASS on 14.5, 15.0, 15.2, 15.3.2 and 15.6, and upgrade PASS
  on 26.5, every one with `same_build` PASS. Before the fix, each of the first five failed new_launch.
- The 15.0 fuzz with the updater off: PASS (220 steps, 0 crashes, 0 hangs, both canaries ran). The first run's
  canary end failed with the update card on screen.
- Not a cmux bug: a person's cmux updates as designed. The harness must pin the build it judges.
- Seen once, not chased: on the 26.5 fuzz rerun a system dialog asked to install the command line developer tools
  for `xcrun` (the vanilla image has none). Which step started it is not known (the fuzz shoots every 50 steps).

### 26.5 hang flag (v3 fuzz): one slow ping, not reproduced

- Step 11 ("New Agent Chat to the Right", seed 1) answered its ping in 2075 ms, 75 ms over the 2 s limit. The same
  step answered in 8 to 90 ms on 14.0, 14.1, 14.3, 26.0 to 26.4, 26.6.1 and 26.6.2. The sample, taken after the
  ping returned, shows an idle main thread (`nextEventMatchingMask`), so it holds no stack of the stall. The host ran
  two VMs and the run made only 93 steps in 10 min (other runs: 250 to 450). The shot at the flag shows the agent
  chat open and normal.

### Harness bug: named keys typed their letters (fixed at cause)

- `rfb.parse_chord("return")` read the name letter by letter, so the VNC client pressed r, e, t, u, n together and
  typed "retun"; "esc" typed "esc" and "down" typed "down". Every palette step of the tour and the fuzz typed its
  title and never ran it, Escape never closed a sheet, and the Settings walk never moved. Seen in the 27.0 tour
  shots: the composer holds "new workspaceretunecho tour-...". Every fuzz run from a230b06e7457 (2026-10-19) to
  this fix covered the CLI actions and the modifier chords only.
- Fix: a name in `KEYSYM` is one key (`tests/test_macos_matrix_rfb.py`). The fuzz suite runs again on every
  release with the fix (table above: "fuzz, fixed tour").

### Crash E: macOS 14.0, the daemon aborts on the first hook (fixed at cause)

- basics' hook step (a producer, a hook running `/usr/bin/touch`, a journal append) on 14.0 (23A339): the bundled
  `bin/cmux` (`cmux-tui`) aborts with `DYLD, missing symbol called` 25 times; every hook after that is lost. 14.5 and
  later have the symbol. Evidence: `artifacts/macos-matrix/14.0-before/` (the .ips, result.json, shots).
- Cause: dda8c8f2a52ad67784895220e26c5387377cc181 (lawrencecchen, 2026-08-09, "fix(tui): preserve process identity
  through cleanup") calls `proc_signal_with_audittoken`, which libsystem_kernel on 14.0 does not export. ld64 binds
  it lazily, so the binary loads and the call aborts.
- Fix: 159b132a3f96 looks the function up with dlsym once and falls back to `kill(2)` after the same identity check.
- Proof in a 14.0 (23A339) VM, the daemon run headless with the same producer, hook and append: the nightly's
  `bin/cmux` (imports `_proc_signal_with_audittoken`) ran the hook, then aborted (`dyld: missing symbol called`,
  exit 134); the fixed build (no such import) ran the hook and stayed alive.
  Class fix: `macho_minos.py exports` checks every import of every Mach-O against the real 14.0 export list
  (`scripts/ci/macos-floor/exports-14.0.bin`, 195,875 symbols of 211 libraries, dumped from the 14.0 guest).

## Smoke (smoke.py)

One line per major. Build perf-1023-2138-v1 = fleet DEV build job 41616be56ffa91bfe6ad62d4 (commit 86d19391a0c, Linux
pool build). Host aws-m4pro-6 (macOS 26.5.2, Tart 2.40.1, the pinned Cirrus Labs base images), run by hand with
vm.sh (the fleet step needs the runner landed). Smoke times are "VM, not comparable".

| Date (UTC) | Build             | macOS           | Result | Failed steps | Crashes | Hang reports | Faults | Note |
|------------|-------------------|-----------------|--------|--------------|---------|--------------|--------|------|
| 2026-10-24 | perf-1023-2138-v1 | 14.8.7 (23J520) | PASS   | -            | 0       | 0            | 0      |      |
| 2026-10-24 | perf-1023-2138-v1 | 15.7.7 (24G720) | PASS   | -            | 0       | 0            | 0      | the image's "Allow sshd-session to find devices on local networks?" prompt is the guest SSH session, not cmux |
| 2026-10-24 | perf-1023-2138-v1 | 26.6.2          | PASS   | -            | 0       | 0            | 0      | reference major; same sshd-session prompt |
| 2026-10-24 | perf-1023-2138-v1 | 14.8.7          | PASS   | -            | 0       | 0            | 0      | second run, hardened smoke (engine check, exit status 0 at quit, required steps) |
| 2026-10-24 | perf-1023-2138-v1 | 15.7.7          | PASS   | -            | 0       | 0            | 0      | second run, hardened smoke |

## Hang C: macOS 15, watchdog trap in a CEF page window's makeKeyAndOrderFront

- Fleet fuzz seed 21 (30 min), macOS 15.7.7, step 536 (`home.muteConversation`), right after a right-click on a
  tab. The main thread was busy for 10 s; the DEV watchdog trapped.
- Main thread: `TabStripView.menu(for:)` > `PaneController.contextMenu` > `PaneController.select` >
  `FocusCoordinator.send` > `FocusEffectApplier.focusPage` > `setPageFocus` > `AgentActivityPageTab.setFocused`
  > `PageWebView.focusPage` > `CEFPageChromiumPage.setFocused` > `CEFTab.grantFocus` > `cmux_shim_set_focus` >
  CEF `SetFocus` > `-[NSWindow makeKeyAndOrderFront:]` > `makeKeyWindow` > `_changeKeyAndMainLimitedOK:` >
  `-[NSView _windowChangedKeyState]` (about 20 levels) > `NSButtonCell bezelConfigurationInView:`.
- Same family as Hang B: a 10 s stall inside an AppKit key-window change that FocusEffectApplier drives.
- Not macOS-15-only: a 30 min run on 14.8.7 trapped the same way (`PaneController.showSelected` >
  `FocusEffectApplier` > `reclaimKeyFromPageWindow` > `makeKeyWindow` > `_windowChangedKeyState`). 26.6.2 did not
  hang in 30 min. Counts: 15 in 3 of 4 runs, 14 in 1 of 1 thirty-minute runs (0 of 3 short ones), 26 in 0 of 1.
  Issue: https://github.com/manaflow-ai/cmux/issues/24913.

## Crash D: stack overflow in ScreenContentView's canvas camera (macOS 26)

- Fleet fuzz seed 21 (30 min), macOS 26.6.2, step 2330: key ⌥⌘= (`canvasZoomIn`); fleet step
  `766a087fc153d567d40a8098`. Exit status 139, `EXC_BAD_ACCESS` "Thread stack size exceeded due to excessive
  recursion".
- Main thread, repeating: `ScreenContentView.viewDidChangeBackingProperties` > `reconcileAndScroll` >
  `reconcile` > `applyCamera` > `-[NSView setBoundsSize:]` > `_NSViewHierarchyDidChangeBackingProperties` >
  `viewDidChangeBackingProperties` again. `applyCamera` sets a bounds size other than the frame size (the canvas
  zoom), AppKit reports that as a backing change, and the override reconciles, which sets the bounds again.
- The code is unchanged at the feat-cmux-next tip (ScreenContentView.swift and ScreenContentView+Canvas.swift).
- The earlier macOS 26 "dead" at step 2952 (a87b5f47) had no report; with the exit diagnostics this rerun shows a
  real crash at another step. The same seed does not give the same steps after the first death and relaunch.

## Exec (OS probes)

| Date (UTC) | Probe           | macOS  | Exit | Output | Note |
|------------|-----------------|--------|------|--------|------|
| 2026-10-24 | url-root-parent | 14.8.7 | 0    | `"/.."` | issue #4529 behavior |
| 2026-10-24 | url-root-parent | 15.7.7 | 0    | `"/.."` | issue #4529 behavior |
| 2026-10-24 | url-root-parent | 26.6.2 | 0    | `"/"`   | fixed by Apple |

| 2026-10-24 | webkit-js-spi | 14.8.7 | 0 | `_evaluateJavaScript:withSourceURL:inFrame:inContentWorld:withUserGesture:completionHandler:` false; `_evaluateJavaScriptWithoutUserGesture:completionHandler:` true; `_callAsyncJavaScript:arguments:inFrame:inContentWorld:withUserGesture:completionHandler:` false; `_evaluateJavaScript:asAsyncFunction:withSourceURL:withArguments:forceUserGesture:inFrame:inWorld:completionHandler:` true | system WebKit |
| 2026-10-24 | webkit-js-spi | 15.7.7 | 0 | true, true, false, true (same order) | |
| 2026-10-24 | webkit-js-spi | 26.6.2 | 0 | true, true, false, true (same order) | |

Verdict paths, checked by hand on 14.8.7 with throwaway probes: exit 1 is FAIL; a `fatalError` (exit 133) and
a compile error are NO-VERDICT; the results upload in every case.

## Fleet steps (cmux-ci, class vm)

| Date (UTC) | Step | Build | macOS | Suite | Result |
|------------|------|-------|-------|-------|--------|
| 2026-10-24 | 1ec9c6df57b9f89652924bef (aws-m4pro-6) | perf-1023-2138-v1 | 14.8.7, 15.7.7 | smoke | PASS, PASS (first end-to-end fleet run) |
| 2026-10-24 | d73d003fafc81a0e4967dfbb (aws-m4pro-6) | perf-1023-2138-v1 | 14.8.7, 15.7.7 | fuzz seed 21 | 14 PASS; 15 FAIL: watchdog trap at step 563 (see "Hang B") |
| 2026-10-24 | e2c9cf16ed1f173dd31bd02d (aws-m4pro-6) | perf-1023-2138-v1 | 14.8.7, 15.7.7 | fuzz seed 22 | 14 PASS; 15 FAIL: one 5 s hang at step 351 (a right-click), no sample (fixed in 52ea1f1890e) |
| 2026-10-24 | 242004ecce1da33452f500c5 (aws-m4pro-6) | perf-1023-2138-v1 | 14.8.7, 15.7.7 | fuzz seed 23 | PASS, PASS |
| 2026-10-24 | 7eb19ffe6c4f94b5ec8122b1 (aws-m4pro-6) | perf-1023-2138-v1 | 15.7.7 | fuzz seed 21, real 30 min (1972 steps) | FAIL: watchdog trap at step 536 (see "Hang C") |
| 2026-10-24 | 766a087fc153d567d40a8098 (aws-m4pro-6) | perf-1023-2138-v1 | 26.6.2 | fuzz seed 21, real 30 min (2490 steps) | FAIL: stack overflow at step 2330, ⌥⌘= canvasZoomIn (see "Crash D") |
| 2026-10-24 | f2ec771b8246d35edf1deb66 (aws-m4pro-6) | osmatrix-f0468dd2-v1 (tip with the launch fix 5e80b800479) | 14.8.7, 15.7.7 | smoke | PASS, PASS (537ab90cf05 broke launch on 14/15 with a missing Swift runtime symbol; fixed) |
| 2026-10-24 | a87b5f477f4d6270f575f6f6 (aws-m4pro-6) | perf-1023-2138-v1 | 14.8.7, 26.6.2 | fuzz seed 21, real 30 min | 14 FAIL (2329 steps): watchdog trap at step 1401, same family; 26: no hang (3045 steps), one exit at step 2952 with no crash report (the windows were gone: a fuzz-caused exit) |

The seed 21-23 runs asked for `--minutes 30` but stopped at the 600-step default (616 with the tour): 5 to 10
min per major. Fixed after them: `--minutes` without `--steps` now walks until the time is up.

## Hang B: macOS 15, main-thread watchdog trap after Import Settings (not reproduced)

- Fleet fuzz seed 21, macOS 15.7.7, step 563 (`browser.link.openInSplit`). Steps 561 (`import.open`) and 562
  (`tab.screenshot`) had already timed out at the 2 s action deadline; the main thread was busy for 10 s and
  `MainThreadWatchdog.checkHang` called `assertionFailure` ("main thread hang: busy over 10.0 seconds"; a DEV
  build traps).
- Main thread at the trap: `ImportSuggestionsCenter.openSettings` > `SettingsWindowService.show` >
  `WindowController.showWorkspace` > `WorkspaceContentController.didShow` > `FocusCoordinator.send` >
  `FocusEffectApplier.focusPage` > `blurChildWindowPage` > `reclaimKeyFromPageWindow` >
  `NSWindow.makeKeyWindow` > `NSApplication._setKeyWindow:` > `NSKeyValueWillChange` (KVO) > `CFEqual`.
  The sample is one moment of a 10 s busy period, so it shows where the thread was, not that this frame looped.
- Replay of steps 0-563 (by hand, aws-m4pro-6): no hang on 15.7.7 or 26.6.2. Not deterministic from the steps;
  not shown to be specific to macOS 15. The .ips, the stderr and the steps are in the step's results
  (`os-matrix-results.tgz` of d73d003f, `15/`).

## Fuzz (fuzz.py)

One line per run. Steps include the 16-step feature tour. "Dead" counts app deaths (each one restarts the app).
Faults are unified-log faults of the cmux processes. Host: cmux15 (macOS 27.0.1, Tart 2.41.1, Cirrus Labs vanilla
images). Nightly = cmux NEXT nightly 3934457894701 (commit ba43ccd). The DEV builds are fleet builds of
the two commits before their rebase (70a778e94d7 = 13a59eca442, 5babe8fcde1 = a9c91e7d417 on feat-cmux-next).

| Date (UTC) | Build                  | macOS  | Seed / input                    | Steps | Crashes | Hangs > 1 s | Dead | Faults | Note |
|------------|------------------------|--------|---------------------------------|-------|---------|-------------|------|--------|------|
| 2026-10-20 | nightly                | 14.8.7 | 2                               | 516   | 0       | 0           | 0    | 0      |      |
| 2026-10-20 | nightly                | 15.7.7 | 2                               | 516   | 0       | 0           | 0    | 0      |      |
| 2026-10-20 | nightly                | 14.8.7 | 3                               | 816   | 1       | 0           | 1    | 0      | crash A at step 113 (Close Window) |
| 2026-10-20 | nightly                | 14.8.7 | replay seed 3, steps 0-113      | 114   | 1       | 0           | 1    | 0      | crash A, every replay |
| 2026-10-20 | nightly                | 14.8.7 | `--minimize`                    | 3     | 1       | 0           | 1    | 0      | minimal: New Incognito Window, Close Window |
| 2026-10-20 | nightly                | 14.8.7 | `repros/incognito-close-14.jsonl` | 2   | 1       | 0           | 1    | 0      | crash A in 6 of 7 replays |
| 2026-10-20 | nightly                | 15.7.7 | `repros/incognito-close-14.jsonl` | 2   | 0       | 0           | 0    | 0      | no crash on 15 |
| 2026-10-20 | nightly                | 15.7.7 | 4                               | 1016  | 0       | 0           | 0    | 0      | see "Action stall" |
| 2026-10-20 | nightly                | 26.6.2 | 5                               | 616   | 0       | 0           | 0    | 0      |      |
| 2026-10-20 | nightly                | 27.0   | 7                               | 616   | 0       | 0           | 0    | 0      |      |
| 2026-10-20 | 70a778e94d7 (repro only, DEV) | 14.8.7 | `repros/incognito-close-14.jsonl` | 2 | 1   | 0           | 1    | 0      | crash A before the fix |
| 2026-10-20 | 5babe8fcde1 (fix, DEV) | 14.8.7 | `repros/incognito-close-14.jsonl` | 2   | 0       | 0           | 0    | 0      | fixed |
| 2026-10-20 | 5babe8fcde1 (fix, DEV) | 14.8.7 | replay seed 3, steps 0-113      | 114   | 0       | 0           | 0    | 0      | fixed |
| 2026-10-20 | 5babe8fcde1 (fix, DEV) | 14.8.7 | 6                               | 816   | 0       | 0           | 0    | 0      | 1 disk-write report (see below) |
| 2026-10-20 | nightly                | 15.7.7 | 8 (default browser skipped)     | 616   | 0       | 0           | 0    | 0      |      |
| 2026-10-24 | perf-1023-2138-v1 (DEV, aws-m4pro-6, Tart 2.40.1, base images) | 14.8.7 | 11, `--minutes 15` | 616 | 0 | 0 | 0 | 0 | max ping 34 ms (VM, not comparable) |
| 2026-10-24 | perf-1023-2138-v1 (DEV, aws-m4pro-6, Tart 2.40.1, base images) | 15.7.7 | 11, `--minutes 15` | 616 | 0 | 0 | 0 | 0 | max ping 35 ms (VM, not comparable) |

## Crash A: macOS 14, swift_task_dealloc abort on Close Window

- OS: macOS 14.8.7 only (15.7.7, 26.6.2 and 27.0 do not crash on the same steps).
- Stack (main thread): `abort` < `swift_Concurrency_fatalError` < `swift_task_dealloc` < cmux +0x5414 (a folded
  async partial-apply resume) < `completeTaskWithClosure`. Stderr: "freed pointer was not the last allocation".
- Steps: New Incognito Window (⌥⇧⌘N), then Close Window (⌃⌘W).
- Cause: `TaskLocal.withValueInTask` (CmuxNextActions) bound the action's task local inside a task started
  with the runtime's `Task.startOnMainActor` below macOS 26 (57d5c1d5fa2). `performClose` spins a nested run
  loop that runs other main-actor jobs (here the incognito close confirmation task). After them the macOS 14
  runtime has no current task, so the task-local pop and the task's frame free go to the no-task allocator.
  Found with an interposer trace of `swift_task_alloc`/`swift_task_dealloc` and the task-local push/pop
  (`FUZZ_DYLIB`).
- Fix: a9c91e7d417. Use the `startOnMainActor` task only from macOS 15.4 (where the stop-lookup marker it
  guards against exists); below 15.4 bind the task local directly.

## Action stall (macOS 15, not a crash)

`palette.makeDefaultBrowser` opens the system's "change your default web browser" dialog. No app input answers
it, and the action stays `in_progress`. From step 793 on (after Rename Space opened), every socket
`action.run` timed out `not_run` while the main thread still answered pings. The fuzzer now skips the
default-browser action. The `not_run` stall itself has no root cause yet.

## Disk writes of the bundled cmux-tui (macOS 14, resource report, not a crash)

During the macOS 14 seed 6 run, macOS wrote a disk-writes resource report (`.diag`) for the bundled daemon
(`Contents/Resources/bin/cmux`): 2.15 GB of writes in 465 s (4.6 MB/s), footprint 45 MB to 179 MB. Heaviest stack:
`cmux_tui_core::journal_ingress::run` > `Mux::commit_session_journal_events` >
`RegistryConnection::append_journal_ingress_events_with_deadline` > `rusqlite::Connection::execute_batch` >
SQLite WAL `pwrite`. The fuzzer typed terminal commands with large output (`yes | head -2000`, 300-character
lines) into a few terminals. The fuzzer first counted this report as a crash; it now records `.diag` files as
`resource-report`.
