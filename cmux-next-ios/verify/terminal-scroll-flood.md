# Scrolling a terminal while an agent streams into it

Aziz, 2026-12-14: scrolling a terminal page lags and hitches while the agent in it (not a
full-screen app) writes a lot. This page says how that is measured, what was wrong, and what
is still open.

## How it is measured

`TerminalFloodBench` (`-CmuxMobileFloodBench`, DEBUG and Demo builds) shows one terminal fed by
a fake Mac inside the app. `-CmuxMobileFloodBenchScroll script` adds a person who scrolls:

| Step (under the flood, then again after it) | What it is |
| --- | --- |
| nudge up | a short drag up, then rest on those rows for 1.5 s |
| slow fling up, fling up, fast fling up | decelerating scrolls at 900, 3,500 and 7,000 pt/s |
| fling down | 2,500 pt/s toward the end |
| jump to bottom | the Jump to bottom pill, after each of the above |

`-CmuxMobileFloodBenchScroll touch` leaves the scrolling to a UI test's real finger
(`XCUICoordinate` drags through UIScrollView's own pan and deceleration).

Workloads:

| Case | Launch arguments | What it is |
| --- | --- | --- |
| busy agent | `-CmuxMobileFloodBenchMode agent -CmuxMobileFloodBenchAgentLines 6 -CmuxMobileFloodBenchAgentHz 60` | Claude Code's screen: the live area erased and redrawn 60 times a second, 6 lines of tool output above it each time (360 rows a second) |
| long session | the same plus `-CmuxMobileFloodBenchPrefillRows 14000` | the same agent with its scrollback at Ghostty's limit (8 MiB, about 17,000 of its rows): old rows are pruned a page at a time while it streams, 10 times in a run |
| `cat` | `-CmuxMobileFloodBenchMode rate -CmuxMobileFloodBenchMbps 10` | 10 Mbit/s of 999-column lines: about 290 rows per display frame, the scrollback (about 11,600 of these rows) replaced in under a second |

`TerminalScrollProbe` looks at the page once per display frame, right before Core Animation
commits it, and files the frame under the page's state (`following`, `reading`, `interacting`),
with `+flood` while output arrives:

| Number | Meaning | Gate |
| --- | --- | --- |
| `blankFrames` | the band a person reads shows a row's height or more of background where the document has rows | 0 (`cat` under the flood: reported) |
| `misplacedFrames` | scrollback rows never change, so a row's pixels must be the ones first seen for it; a frame placed at the wrong rows, or drawn for another viewport, shows others | 0 (agent cases) |
| `readerMovedFrames` | while the page rests on rows the person scrolled to, they moved on screen | 0 |
| `followBackFrames` | a following page went back up by more than a row and a half | 0 (agent cases) |
| `unexpectedSteps` | a gesture left the page in the wrong state (a fling up must end `reading`, Jump to bottom `following`) | 0 |
| `restBelowBottomPt` | how far the page rests from the last row once the output stopped | ≤ 0.5 |
| `hitchMsPerS`, `intervalP99ms`, `intervalMaxms` | display link intervals over 1.5 frames, as milliseconds lost per second | reported |
| `processCPUmsPerS`, `mainCPUmsPerS` | CPU of the whole app and of the main thread | reported |

The gates are counts, so they are the same on a loaded simulator host and on a phone. Frame
times are not: a simulator has no 120 Hz display and shares its host, so hitch numbers are
reported, never asserted (CLAUDE.md, performance never blocks).

Run it:

```sh
# simulator, with a recording
cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
  --arg test --arg ui=TerminalScrollWhileStreamingUITests --arg video
# the numbers as a bench (reads the step's evidence.zip)
scripts/bench/cmux-bench ios-terminal-scroll --import artifacts/ios-sim/evidence.zip --no-ledger
# a phone: launch the tagged build with the arguments above plus
# -CmuxMobileFloodBenchScrollNoRows (frame times only), then read Documents/flood-bench.json
```

FlowSuite flow: `terminal-scroll-while-streaming`.

## What was wrong

### Jump to bottom showed blank rows above the composer

Before, with the busy agent, every Jump to bottom ended on frames whose last rows were the
page's background: 5 to 12 blank frames per run on the simulator (3 taps under the flood, 4
runs), and 20 to 21 with `cat`. Nothing else was wrong in the agent case: no misplaced frame
in about 64,000 row comparisons per run, no reader's row moved, every gesture ended in the
right state.

Two causes, both the same fact: while output streams, the page knows rows a display frame or
more before the frame that draws them is on screen.

1. **The glide aimed at the document's end.** `BottomGlide` eased the offset to
   `maxOffsetY`, which the output path grows as bytes are parsed. The frame that draws those
   rows comes a frame later, so the last steps of the glide ran past the surface's last row.
   Now a step goes no lower than the frame on screen reaches (`frameReach`,
   `BottomGlide.stepOffset`), and the glide's end follows the bottom the way output does: the
   page moves with the frame that draws the rows. From far up, the glide also enters in the
   transaction of the frame it waited for (`framePlaced`), not a display tick later.

2. **The end was asked for by a row number that was already stale.** Near the end,
   `updateViewport` asked Ghostty for row `total - surfaceRows`. Ghostty reads a row at or
   below its active area's top as "the active area", and anything above it as a row to pin.
   With rows arriving between the page's count and the request, the same request was the
   active area one time and a pin a few rows above it the next. The frames alternated, and
   each pinned frame moved the surface back up under a page that had already gone down to the
   one before it:

   ```
   place 4542>4560   off=72770.7 reach=72844   (active area)
   place 4560>4554   off=72770.7 reach=72748   BLANK (pinned 6 rows up)
   place 4554>4573   off=73021.7 reach=73052   (active area)
   ```

   Now a page that follows, or glides to the bottom, asks for the newest rows by name
   (`TerminalSurfaceView.scrollToNewestRows`: a row no scrollback holds). A reader resting
   near the end still asks for its row.

### Older rows fetched under a finger rebuilt the page with nothing over it

Aziz, 2026-12-15, from a recording of a phone on a long Codex session: "hitches, blinks, a weird
large gap at the very top, subtle layout shifts". The bench above never showed these: it streams
every row to the phone as live output. A real terminal opens with its latest screen only
(`replay_history_rows`), and the older rows come 2,000 at a time when the reader nears the oldest
row held. That answer is a second attach: the mirror is reset and every row is written again.

The fake Mac now keeps a scrollback and answers as the daemon does
(`-CmuxMobileFloodBenchHistoryRows N`, `-CmuxMobileFloodBenchLinkMs MS` for the link's delay), and
`TerminalOlderRowsWhileStreamingUITests` scrolls into it with real touches:

| Case | Before (simulator, iPhone 17 Pro, 90 ms link) | After |
| --- | --- | --- |
| a finger pulls down at the oldest row held | 54 to 71 frames with the rows being rebuilt and nothing over them (up to 900 ms in a row), the place dropped, four fetches back to back (to 16,000 rows) and the reader left at the first line | 0 such frames; the rows are placed under the page by their text, the finger carries on, the still is up 42 to 45 ms |
| flinging up through 9,000 lines | every later fetch asked at the oldest row (offset -106), after the fling had stopped against it; two replays back to back | asked eight pages ahead (offset 6,878), placed mid-fling in 93 ms, the fling goes on |
| a Codex-style agent, flung to the top | 362 of 362 frames at rest mostly empty: a page of empty rows above the first row written | 0 |

What was wrong:

1. **No still under a gesture.** `freezeLastFrame` returned while a finger or a deceleration
   owned the page, so the reset showed through until the replay was parsed and drawn. Now a
   snapshot of the surface goes into the scroll view and moves with the finger.
2. **The place was dropped.** The restore cleared its mark and then refused to run mid-gesture;
   the reset also stopped a fling and set the scroll state to following. Now the rebuild keeps
   the gesture: when the replay is in, the reader's rows are found in it by text
   (`TerminalReadingMark.find`), the document is measured again, and the offset moves with the
   rows added above (`TerminalScrollView.moveContent(by:)`), under the finger or the fling.
3. **Asked too late, and for too few.** A fetch was asked within one page of the top, so the
   page stood at the top and asked again as soon as each answer came. It is asked eight pages
   ahead (`olderRowsLead`). The allowance was counted from the Mac's end, which moves while
   the agent writes; it now includes the rows already held (`loadOlderHistory(holding:)`).
4. **The page could start above the first row written.** The document's top never goes below
   the cursor, and the cursor could stand in the mirror's rows above the Mac's screen: setting
   a scroll region homes it, and home was the mirror's first row (`TerminalRowShift` now
   follows a region change with a move to the Mac's own home, and the cursor is held to the
   Mac's screen for that rule). A top read there stayed, replay after replay; it is read again
   after every replay (`originScanDue`).

### A fling up met the oldest row held and sprang back

Aziz, 2026-12-15, a second recording of a phone (the build with the fixes above): "when I jump to
top to show a new page the scroll hits back at me". Flick after flick up through a long streaming
terminal, the page ran into the oldest row the phone held, sprang back and rested there, a row
that is not the start of the history: 4 times in 12 s, once for every 2,000 rows.

From the recording, frame by frame (the stream numbers its lines): the page moved 560 lines in
0.54 s, 37,000 pt/s, and 20 to 45 lines a frame after a flick that caught the last one's fling
(44,000 to 95,000 pt/s). The rows came 150 to 220 ms after the page stopped against the oldest
row, once not within 560 ms. They were asked for 7,000 pt from that row (`olderRowsLead`, eight
pages), which the reader crossed in 50 to 100 ms; a fetch is a channel, three round trips and a
replay of every row held, about 300 ms on that link. The lead was a distance; what it has to
cover is a time, at the reader's speed.

Now the rows are asked for by where the gesture has the page when a fetch asked now can be in
(`TerminalOlderRowsPlan`): where the fling comes to rest (its speed over 2.002), and where the
pace of the last half second has the page after twice the last fetch's measured time. The fetch
brings as many 2,000-row chunks as that takes (at most three). A fling that still runs into the
oldest row held (the first hard flick on a link slower than assumed) goes on into the rows when
they come while the page springs back, at the speed it has left (`carryFlingIntoOlderRows`);
the spring is UIKit's own at the start of the history, as before.

`TerminalOlderRowsWhileStreamingUITests`, iPhone 17 Pro simulator, iOS 27.2. XCUITest waits for
an idle app before and after each drag, 3.5 s apart while output streams, so each fling was over
before the next and the page never came near the oldest row. The cases skip those waits
(`withoutIdleWaits`): flicks 0.4 to 0.7 s apart, the page at 12,000 to 15,000 pt/s after a
flick and 8,500 to 10,500 pt/s over half a second, a quarter of the recording's speed. So the
proving case has the fake Mac answer a quarter as fast (`-CmuxMobileFloodBenchLinkMs 450`,
about 1 s to a fetch): the reader covers the same 10,000 pt while a fetch is out.

| Case | Before | After |
| --- | --- | --- |
| flicks, a fetch of 1 s (`testAFlingUpNeverStopsAtARowThatIsNotTheStartOfTheHistory`) | asked 6,850 pt from the oldest row at 12,900 pt/s; the fling ran into that row 750 ms later at 14,700 pt/s, 230 ms before the rows; the next fetch was asked from the spring (offset -106). Fails | asked 22,700 to 27,000 pt from it, four fetches of 960 to 1,050 ms, each in with the reader 17,700 pt or more from the oldest row. Passes |
| flicks, a fetch of 580 to 680 ms (250 ms answers) | rows in with the reader 1,050 to 2,950 pt from the oldest row | asked 14,700 to 27,100 pt from it, in at 11,400 to 21,200 pt |
| flicks, a fetch of 250 ms (`...OverAFastLink`, the recording's link) | asked at 6,800 pt, rows in at 2,300 to 4,800 pt | asked at 11,100 to 13,100 pt, in at 8,300 to 9,700 pt |
| the old rule and a fetch of 1 s (`testAFlingThatRanIntoTheOldestRowHeldGoesOnIntoTheRowsThatCome`, `-CmuxMobileOlderRowsByPlace`) | the page springs back and rests at the oldest row held | the rows land 240 ms after the fling ran out, the reader's rows stay where they are on screen, and the fling goes on at 5,300 pt/s |

What the simulator did not give: synthesized touch records (`XCSynthesizedEventRecord`) moved
this page on some runs and not on others and never left it a fling, and a faster XCUITest stroke
(16,000 against 10,000 pt/s) left the page no faster. A reader at 37,000 pt/s is a phone's.

### The page moved by its indicator, and rows rebuilt under a reader at rest

Aziz, 2026-12-15, a recording with the fix above installed: "a blinking-ish effect". Frame by
frame it is three things, and `TerminalRowsOnScreenWhileStreamingUITests` has a case for each
(the fake Mac writes a build log whose lines wrap to three rows, `-CmuxMobileFloodBenchAgentStyle
wide`; the indicator's thumb is found through `-CmuxMobileFloodBenchThumb 1` and held with a real
touch):

| What | Before (simulator, iPhone 17 Pro) | After |
| --- | --- | --- |
| the scroll indicator held and dragged through 4,000 rows | 37 frames with background where the terminal has rows (the page moved up to 313 rows a frame; the frame holds 53 beyond the page) | 0; the frame stood off its rows in 25 to 45 frames, with the page |
| older rows arriving under a reader at rest | Jump to bottom hidden and shown again inside every rebuild | stays |
| the line at the top of the page after a rebuild of wrapped lines | another line (48 pt) in 1 or 2 of 7 rebuilds | the same line after every rebuild (7 a run; iPhone 17 Pro and iPhone 16e) |

1. **UIKit's own moves had no gate.** A move the screen makes waits for the frame that covers
   it (`TerminalScrollGate`). The indicator's drag is UIKit's: it sets the offset, a hundred
   rows or more per display frame, and the frame for the new viewport is presented a display
   frame later, at rows the page has left. While a gesture moves the page past the rows the
   frame holds, the frame now stands where it covers the page (`coveringTop`), and goes back to
   its rows' place with the first frame that covers them. The reader sees the last rows drawn
   under a moving thumb, never the background. The probe counts those frames
   (`displacedFrames`) and counts one as blank unless the page outran the frame.
2. **A reset under a reader at rest goes through following.** The scroll model is reset until
   the reader's place is put back, and the page's still stands below the composer, so Jump to
   bottom left and came back. It keeps its state while a reading place waits.
3. **The whole-screen read did not number rows.** `TerminalScreenRows` took Ghostty's rectangle
   read for one line per row; it comes back with soft-wrapped rows joined (1,652 lines for 4,657
   rows). With wrapped lines the reader's rows were never found by their text, and the place
   fell to the rows at the end, which are addressed through the scrollbar's last report: a line
   that arrived since moved the place by its rows. A read with a row wider than the grid is cut
   into rows, and a mark near the end is read from it.

Open after these, both in the dark case's runs and marked a known, non-strict failure there:

- **A frame on screen before the screen is told of it.** As a finger leaves the newest rows the
  first viewport is asked for, 25 rows up. In 3 of 5 dark runs (none of 5 light) the layer held
  that frame while `presents` had not moved, so it stood at the rows of the viewport before it:
  1 to 7 frames of rows 25 lines off, at the start of a fling. `TerminalSurfaceView` counts a
  present only for `contents` set on the main thread.
- **The end of an indicator drag at the first row** (iPhone 16e): the rows of the drag stayed
  for 8 frames after the page reached the first row, 4 of them under the gap UIKit opens when
  the finger is above the indicator's track.

### Not found on the simulator

- No scroll offset fighting auto-follow: a reader's rows never moved (0 of the 500 to 600
  frames a run spends resting on scrolled-to rows), and a drag or a fling is never touched by
  `applyScroll`.
- No relayout or redraw of the grid on the main thread per chunk: with the frame log on, the
  main thread's work per frame under the agent's flood is p95 1.2 ms while a finger or a fling
  owns the page, 0.3 ms while reading, 2.6 ms while following (the row read that places each
  frame, 1.1 ms p95). Output batches are coalesced to one per display frame.

## Open

- **Older rows still come as one replay of everything held.** A fetch is a new attach that
  writes every row again, so it takes longer the more the phone holds (240 ms at 3,300 rows,
  420 ms at 8,100 on the fast fake link), and the phone's 8 MiB mirror bounds how far up a
  reader gets. The daemon can replay a window (`replay_history_start`, PROTOCOL.md); the phone
  does not ask for one. With it a fetch would cost the same at any depth, and rows could be
  kept and fetched ahead without a reset.
- **A fling that outruns the rows still springs.** When a fetch is slower than the last one
  said, the page shows the rubber band until the rows land (240 ms in the test), then goes on.
  Rows that land later than 0.45 s find the page at rest at the oldest row held.
- **120 Hz on a phone.** The simulator cannot show a ProMotion hitch. One thing to check
  there: Ghostty redraws and presents a frame for every output wake, also while the viewport
  is parked in the scrollback and nothing in it changed (`present-known.reading+flood` is one
  present per display frame). That costs GPU and a main-thread hop per frame for an identical
  picture; the fix would be in the renderer (skip the present when no row in the viewport was
  rebuilt), which means a GhosttyNextKit change and a pin move.
- **`cat` at 10 Mbit/s.** At about 290 new rows per display frame with the scrollback at its
  limit, a page of rows is pruned every other frame and consecutive frames share no row, so a
  frame cannot be placed by its pixels and Jump to bottom still shows single blank frames
  (3 to 8 in a run, from 20 to 21). The agent's cases do not go there: the long session, pruned
  10 times while the gestures run, shows none.
