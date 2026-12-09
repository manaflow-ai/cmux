# UX parity gate

Rule 8 of [docs/infinite-lists.md](../../docs/infinite-lists.md): making a list faster or lighter must not change
how it looks. This check captures the shipped list and the head in the same states and diffs them pixel by pixel.

## Run it

One fleet step builds the head (the step's ref) and the shipped app (`base=`), runs the list's parity UI suite
against each on the same simulator, and compares:

```bash
cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref HEAD_SHA \
  --arg shots --arg ux-parity=WorkspacesParityUITests --arg base=BASE_SHA \
  --env CMUX_CI_XCODE_APP=/Applications/Xcode_27.2.app --artifact artifacts/ios-sim/evidence.zip
```

`shots ux-parity=SUITE base=SHA` is the fleet controller's spelling of `ux-parity ui=SUITE base=SHA` until the
controller lists the mode. The head ref must contain the suite and this tooling; the base needs only the app (the
same UI test runner drives both builds, pointed at the base app through the `.xctestrun`). For a PR whose branch
predates the gate, merge the gate's commit into it on a throwaway branch.

How old a base can be: the base app must answer the suite the same way the head does. For Workspaces that
means the list rig (`CMUX_MOBILE_LIST_SCREEN`, `_COUNT`, `_SIGNALS`, `_BUMP_ID`, `_REMOVE_ID` and the
`bump`, `remove`, `mac-offline` signals), the demo drivers `retry-first-launch` and `retry-workspaces`, and
the identifiers `workspaces.list`, `workspace.row.ID`, `workspaces.empty.all`, `workspaces.loading` and
`workspaces.retry`. A base without one shows up as a missed state (`uimiss`), which fails the state rather
than passing it; pick a newer base, never a fixture that only the head has. The suite runs with Reduce Motion
on and only one UI suite per step; cold-launch suites (`*ColdUITests`) are refused, since they reinstall the app.

`evidence.zip` holds `ux-parity/`:

- `REPORT.md`: the pass/fail table, one row per state and look (light, dark), with the changed pixels, their
  bounding box and vertical bands in points;
- `verdict.json`: the same, for tools;
- `STATE-LOOK-before.png` (base), `STATE-LOOK-after.png` (head), `STATE-LOOK-diff.png` (the head washed out,
  differing pixels magenta, masked areas cyan).

`SUMMARY.md` repeats the table. The step fails when any state fails.

## The rule

- A pixel differs when a channel moves more than 16 of 255 (the simulator's antialiasing noise, measured for
  `ios_gate_screen_diff.py`).
- A state passes when at most 1% of its unmasked pixels differ. Measured on 2026-12-03:
  - Noise: two runs of the same Workspaces tree on two hosts differed by at most 0.43% (insert-above, dark). All
    of it was the working rows' spinner and "is working" shimmer, which run on the clock. The other states
    differed by 0 to 0.35%.
  - The smallest real change: shipped against the PagedList port, the smallest was 1.46% (filter-menu,
    dark).
  - Change the tolerance only with a control run that shows why.
- The status bar (top 62 pt) is masked and overridden to 9:41 on both runs. Add a mask for a caret or a clock
  with `--mask X,Y,W,H` (points) in `scripts/ci/ios_ux_parity.py`.
- Device: a standard iPhone only, iPhone 17 Pro by default (`device=iPhone,17,Pro,Max`, `iPhone,16e` or the SE
  also pass). The step refuses an iPad or a foldable or dual-screen variant.
- Reduce Motion is on, so no shimmer or transition is mid-flight in a still. Animation itself is not judged by
  stills: add `video` to a plain `test ui=SUITE` run of each ref and compare the recordings.
- A state that either run could not reach (`uimiss~~...`, with its reason) or that one run lacks fails.

## Add another list

1. Write `cmux-next-ios/UITests/<List>ParityUITests.swift`, a `UIStateCaptureCase` with one `Scene` per state
   and a group of its own (`<list>-parity`). Copy `WorkspacesParityUITests.swift`.
2. Cover every state of rule 8: top, middle, after a fling, insert above, live update, section change, reorder,
   empty, loading and error. A state the list does not have (a list with no sections) gets a scene that
   shows why, named in the suite's doc comment.
3. Keep it deterministic:
   - use the list rig's fixture data (`CMUX_MOBILE_LIST_SCREEN`, `CMUX_MOBILE_LIST_COUNT`, `LIST_PASSES=0`,
     `LIST_SETTLE=0`) or a DEBUG demo driver (`-cmux-mobile-demo NAME`);
   - scroll with held drags of fixed lengths (`RowFrames.drag`), never "until row X is in the middle": the
     same drag lands on different rows when the row heights changed, which is what the gate should see;
   - make changes with the rig's signals (`RigSignal.post`, `CMUX_MOBILE_LIST_SIGNALS=1`), which the shipped
     app must already handle; a new signal reaches the gate only once the shipped app has it;
   - wait for the rows to settle (`RowFrames.settled`) and the scroll indicator to fade before the shot.
4. Run it with the same command, `ux-parity=<List>ParityUITests`, base at the shipped look, head at the change.
