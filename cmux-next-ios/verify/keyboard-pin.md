# Keyboard pin: Chief and terminal composers on iOS 26 and 27

Branch `feat-cmux-next-ios-keyboard-pin`, 2026-10-28. The composer must stay
right above the keyboard through show and hide, interactive dismissal,
rotation, a hardware keyboard, iPad keyboards and content scrolling, in Chief's
conversation and the terminal, on iOS 26 and iOS 27. Earlier work on the agent
chat's dock is in `keyboard.md`.

## What was wrong

Measured on iPhone 17 Pro simulators (iOS 26.5 and 27.0) and iPad Air 11-inch
(M4) simulators running the iPhone app in compatibility mode (iOS 26.5 and
27.0), with the base build plus this branch's trace (`640939107c0f`).

| Case | iOS 26.5 | iOS 27.0 |
| --- | --- | --- |
| Chief: tap the composer | Pinned, 15.7 pt above the keyboard | The keyboard covered the composer by 300 pt on every show; it stayed at its resting place |
| Terminal: tap the composer | Pinned, 14 pt above the keyboard | Pinned on the first show; after a device rotation the keyboard covered the key row and the composer by 205 pt |
| Interactive dismissal | Composer follows the finger | Once in the state above, the keyboard slid with the finger while the composer held (a gap of about 157 pt), then dropped on release |
| iPhone app on iPad | The iPhone keyboard inside the app's window; pinned | The iPad's own keyboard across the iPad's screen; Chief's and the terminal's composers were covered (321 and 217 pt) |

Cause, from the per-frame trace:

- On iOS 27.0 with a hardware keyboard attached (the simulator always reports
  one), `UIKeyboardLayoutGuide` can read a full-width keyboard at the bottom as
  undocked: it sits at the view's bottom with zero height. Both composers were
  pinned to it. In the terminal a rotation flipped the guide into that state
  with no keyboard notification at all. In that state UIKit still moves the
  keyboard with the finger during an interactive dismissal, but neither the
  guide nor the keyboard's placeholder view reports it.
- An iPhone app on an iPad running iOS 27.0 sees a 375 x 667 screen, but its
  keyboard notifications carry the iPad keyboard in iPad points
  (`0, 881, 820 x 299` on an 820 x 1180 iPad). The app's window fills the
  iPad's height, so the keyboard's top in the app is 881 x 667 / 1180 = 498 pt.

## The fix

`MobileKeyboardDock` (CmuxMobileSupport) owns where a composer docks: a layout
guide whose top edge is the docked keyboard's top edge, or the resting line.

- Shows, hides and frame changes come from the keyboard's notified frame,
  applied inside the keyboard's own animation, so the composer rides its curve.
  Only a keyboard that reaches the view's bottom edge counts, so a floating or
  split keyboard leaves the composer at rest.
- During an interactive dismissal the finger places the guide: the keyboard's
  top is the finger plus the guide's `keyboardDismissPadding`, which is where
  UIKit draws it. UIKit's own layout guide is not used: at the let-go it drops
  to the bottom in 0.011 s, before any handler runs, so a composer on it jumped.
- A release holds the dragged position until UIKit's notification animates the
  rest. A dismissal the finger called off settles on the keyboard's did-change,
  or, with no notification at all, once the keyboard has stood still for 0.5 s.
- A notified frame wider than the app's screen (the iPad keyboard of an iPhone
  app) is scaled to the app's points.

Chief's conversation, its reply thread, edit overlay, apps menu and New
Message, and the terminal's bottom stack, hang from the dock's guide.

## How it was measured

- `-cmux-mobile-kbd-pin-trace` (DEBUG) writes one line per display frame to
  `Documents/kbd-pin-trace.txt`: the keyboard as drawn (its placeholder), the
  focused composer field, the system keyboard layout guide (`kg`), the dock's
  guide (`dg`), the content's bottom edge, and one line per keyboard
  notification. A 1 pt label (`debug.kbd-pin`) carries the latest line for UI
  tests.
- `verify/record-keyboard-pin.sh <udid> <dir> <label> <demo> [steps]` drives a
  composer with real touches (AXe): show, swipe, slow drag, fling, a dismissal
  called off, a hardware key. It records the screen, takes a screenshot after
  each step settles, and runs `verify/scripts/kbd_pin_trace.py`.
- `UITests/ComposerKeyboardPinUITests.swift` (Chief, terminal) checks the
  settled pin after a show, an interactive dismissal, a second show, a
  rotation and back, and on iPad a pinch on the keyboard.
- Builds: Debug, Xcode 26.6 and Xcode 27.0, on aws-m4pro-2 (iOS 27.0 runtime
  installed there for this work). Runs one simulator at a time.

Placeholder caveats, both seen in recordings: UIKit does not move the keyboard
placeholder during an interactive dismissal (so the analyzer reads the keyboard
from `kg` there), and in an iPhone app on an iPad with iOS 27 the placeholder
keeps the iPhone keyboard's size (so the gap there is checked from simulator
screenshots).

## Results

Final head `bb1de92c`, Debug builds with Xcode 26.6 (and Xcode 27.0 for the
iOS 27 UI test), aws-m4pro-2. Before = base plus this branch's trace only.

| Composer, simulator | Docked gap before | Keyboard over field before | Docked gap after | Keyboard over field after |
| --- | --- | --- | --- | --- |
| Chief, iPhone iOS 26.5 | 15.7 pt | 0 frames | 15.7 pt | 0 frames |
| Chief, iPhone iOS 27.0 | -300.3 pt | 3094 frames, max 300 pt | 15.7 pt | 0 frames |
| Terminal, iPhone iOS 26.5 | 14.0 pt | 2 release frames | 14.0 pt | 3 release frames |
| Terminal, iPhone iOS 27.0 | -205.0 pt | 2340 frames, max 219 pt | 14.0 pt | 3 release frames |
| Chief + hardware key, iOS 27.0 | -300.3 pt | 65 frames | 15.7 pt | 0 frames |
| Terminal + hardware key, iOS 27.0 | -205.0 pt | 159 frames | 14.0 pt | 0 frames |

"Release frames": 1 to 3 frames at the end of a drag where the trace's keyboard
reading has not caught up with the release; the same count before and after on
iOS 26, and the recordings show the composer above the keyboard there.

While the keyboard moves (show, hide, the settle after a drag), Chief's field
stays within 9 to 12 pt of its docked gap on every frame on both versions,
the same as before on iOS 26. The terminal's worst figure (about 57 pt on a
show) is its key row folding in as the keyboard comes up, unchanged from base.

UI tests at the final head:

- `ComposerKeyboardPinUITests` (Chief, terminal): pass on iPhone iOS 26.5
  (Xcode 26.6 build) and iPhone iOS 27.0 (Xcode 27.0 build, and the Xcode
  26.6 build). On the base both fail on iOS 27.0 (keyboard over the field by
  300.3 and 205.0 pt) and pass on iOS 26.5.
- `TerminalComposerDockUITests` (composer bar work, #25788): pass on iOS 27.0.
- iPad iOS 26.5: Chief passes; the terminal test fails at the interactive
  dismissal step on the base and on this branch alike (the drag does not take
  the keyboard away in the compatibility window).
- iPad iOS 27.0: not verified at the final head (see Open items).

## Open items

- iPad iOS 27.0 (an iPhone app in compatibility mode): the dock converts the
  iPad keyboard's frames, and a screenshot on an intermediate build showed the
  composer above the iPad keyboard on a second show. At the final head the UI
  test could not raise the keyboard (no keyboard on screen at the first show)
  and the screenshot rig tapped the iPad's Dock, so this is unverified.
- iPad iOS 26.5, terminal: the UI test's interactive dismissal does not take
  the keyboard away, on the base too. Not investigated.
- Swift package tests (`CmuxConversation`, `CmuxMobileSupport`): not run; the
  build controller timed out on every job request for the last hour of this
  work. The app and its UI tests compiled with Xcode 26.6 and 27.0.
- Split and floating keyboards were not exercised: the app is iPhone-only and
  an iPhone app on iPad cannot float its keyboard in these runs.
- Real devices were not used (no real-phone verification was requested).

## Caret trace on a phone

Chief's caret was seen about 34 pt up, above the composer field's top edge, on a
phone and in no simulator (2026-12-06). The Caret Trace developer switch records
the readings that place the caret, on the phone itself, for as long as it is on.
It is off by default.

- Turn it on: Settings > Developer > Switches > Caret Trace > On. From the Mac
  the phone is plugged into: `cmux-next-ios/scripts/switch.sh --tag <tag> set
  debug.caretTrace on` (`--bundle dev.cmux.mobile.dev` for cmux Dev). Or open
  `cmux-dev://switch?name=debug.caretTrace&value=on`. It applies at once, with
  no relaunch; Off stops it. Only builds with the Developer page have it (DEBUG
  and Demo: a tagged dev build, cmux Dev, the Demo build); cmux INTERNAL and the
  App Store app do not.
- What it writes (`CaretTrace`, CmuxMobileShell): while a composer field is
  focused, a line for each frame on which its geometry moved: the window size
  (`win`), the field, the keyboard's top (`kb`), the dock (`dg`), the drawn
  caret's top, bottom and x (`cr`), `crm`, `vis`, `gl`, `tvo`, `sel` or `ln`.
  The caret's blink alone writes nothing. Each such line carries every token of
  `KeyboardPinTrace.caretReading` (`cr`, `crn`, `crk`, `crp`, `crm`, `vis`,
  `gl`, `tvo`, `tvc`, `tvh`, `tvs`, `sel`, `tl`, `ln`, `lp`, `cv`, `cc`) plus
  the field's top and bottom (`fy`, `fb`). It also writes a line for each keyboard
  notification (the same `ev=` lines as `kbd-pin-trace.txt`), focus change
  (`ev=focus`, `ev=blur`), and change of the app's activity (`ev=active`,
  `ev=inactive`). `ev=start` gives the phone's model, iOS, the app's version and
  bundle; `ev=stop` marks the switch going off. Every line starts with `t=`
  (seconds since the trace started) and `wall=` (UTC, to the millisecond).
- It draws nothing: no probe label, and no view, responder or layout changes.
  Its display link runs only while a composer field is focused, and the file's
  writes run off the main thread. The launch argument
  `-cmux-mobile-kbd-pin-trace` and its probe are unchanged.
- Checked in a simulator by `UITests/CaretTraceUITests.swift`: the switch turned
  on through the link, Chief's composer focused and typed in, the switch turned
  off; the file holds the start, the focus, the keyboard's notifications,
  readings with every token and no two alike in a row, the stop, and nothing
  typed after it. `CmuxMobileShellTests/CaretTraceTests` covers the switch's
  default and the rolling file.
- Where: in the app's container, `Documents/caret-trace/caret-trace.txt`. Past
  2 MiB it becomes `caret-trace.1.txt` (the previous one becomes
  `caret-trace.2.txt`, and the one before that is deleted), so at most three
  files, about 6 MB, hold the newest readings. A relaunch appends to the same
  file. A failed write (a full disk) drops the line.

Copy it off a dev-signed phone from the Mac it is plugged into. The bundle id is
the build's: `dev.cmux.mobile.<tag>` for a tagged dev build,
`dev.cmux.mobile.dev` for cmux Dev, `dev.cmux.mobile.demo` for the Demo build.

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun devicectl list devices    # the phone's identifier
xcrun devicectl device copy from --device <udid> --domain-type appDataContainer \
  --domain-identifier dev.cmux.mobile.<tag> --source Documents/caret-trace --destination ./caret-trace
```

Or one file at a time: `--source Documents/caret-trace/caret-trace.txt
--destination ./caret-trace.txt`, then `caret-trace.1.txt` and
`caret-trace.2.txt`.

The lines where the drawn caret's top is above the visible text's top, oldest
first:

```bash
cat caret-trace/caret-trace.2.txt caret-trace/caret-trace.1.txt caret-trace/caret-trace.txt 2>/dev/null |
  awk '{ delete v; for (i = 1; i <= NF; i++) { n = index($i, "="); if (n) v[substr($i, 1, n - 1)] = substr($i, n + 1) }
         if (v["cr"] == "" || v["cr"] == "-" || v["vis"] == "") next
         split(v["cr"], c, ","); split(v["vis"], s, ",")
         if (c[1] + 0 < s[1] - 1) print }'
```
