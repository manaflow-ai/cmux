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
| `misplacedFrames` | scrollback rows never change, so a row's pixels must be the ones first seen for it; a frame placed at the wrong rows, or drawn for another viewport, shows others. (The rows seen are forgotten when a following page's copy drops its oldest page: that report has no count of the rows dropped.) | 0 (agent cases) |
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

1. **The glide aimed at the document's end.** `EdgeGlide` (then `BottomGlide`) eased the offset to
   `maxOffsetY`, which the output path grows as bytes are parsed. The frame that draws those
   rows comes a frame later, so the last steps of the glide ran past the surface's last row.
   Now a step goes no lower than the frame on screen reaches (`frameReach`,
   `EdgeGlide.stepOffset`), and the glide's end follows the bottom the way output does: the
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
| older rows arriving under a reader at rest | Jump to bottom hidden and shown again inside every rebuild | stays (2026-12-22: until the page is placed. A page clamped on its way there still hid it, and in one run it did not come back) |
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
4. **The frame was moved over rows no frame had drawn.** At the newest rows of a page that
   follows, UIKit's rubber band has the page past the last row drawn, and rows parsed since are
   in the document a display frame before their frame. Rule 1 took them for rows the page had
   outrun and moved the frame down over them: every row on screen went down by them for one
   frame and back (2 to 5 frames a run). When the document grew after the page's tick instead,
   the probe counted the band's gap as blank rows (2 frames, in 2 of 12 runs). The frame stays
   at its rows there (`surfaceTop`), and the probe counts such a frame by itself
   (`bandAtEndFrames`).
5. **A page that follows stayed with UIKit's deceleration.** After the indicator was let go at
   the newest rows the end passed the page within a few frames and the deceleration ran on
   short of it: 1 to 4 pt a frame for two seconds, 113 to 120 rows behind, then a jump there
   (every run, also before rules 1 to 3). The deceleration ends once the page is short of the
   end and the frame on screen covers it (`didScroll`), and the page follows.

Rows that land while the page is in UIKit's spring at the oldest row held (older rows are asked
for by where a gesture takes the page, so at a fast link they do) are placed under it: the page
moves by the rows put above the reader's, to the point, and the row above them takes the
spring's gap. The at-rest case's link is 900 ms so its rows land after the page stands;
`testOlderRowsArriveWhileThePageIsPastTheOldestRow` keeps the 400 ms link and checks that move.

Open after these, both in the dark case's runs and bounded there (16 frames):

- **A frame on screen before the screen is told of it.** As a finger leaves the newest rows the
  first viewport is asked for, 25 rows up. In 3 of 5 dark runs (none of 5 light) the layer held
  that frame while `presents` had not moved, so it stood at the rows of the viewport before it:
  1 to 7 frames of rows 25 lines off, at the start of a fling. `TerminalSurfaceView` counts a
  present only for `contents` set on the main thread.
- **The end of an indicator drag at the first row** (iPhone 16e): the rows of the drag stayed
  for 8 frames after the page reached the first row, 4 of them under the gap UIKit opens when
  the finger is above the indicator's track.

### Older rows were asked for past what the phone's copy holds

Found while measuring rebuilds of a long history (2026-12-16,
`testARebuildOfALongHistoryDoesNotHoldTheMainThread`): a reader who kept flinging up through
a history longer than the phone's copy of the terminal can hold got a rebuild twice a second
for as long as they kept flicking or pulling near the top (21 in 13 s in one run), each replay
larger than the last.

The copy is a Ghostty terminal with 8 MiB of scrollback, about 17,000 of the bench's rows
(16,873 to 17,760: it drops a page of 886 at a time). Older rows come as a new attach that
replays the newest N rows from the terminal's end, and each fetch asks for 2,000 more than the
last (`DaemonTerminalSession.loadOlderHistory`). Once N is more than the copy holds, the
replay's oldest rows are dropped as it is parsed: the copy ends with the rows it had and none
older, the reader still stands near its oldest row, and nothing said so, so the screen asked
again at once, for more rows still (`TerminalViewController.askForOlderRows`).

Now the screen knows when the copy is full (`mirrorFull`) and asks for no older rows while it
is: from a prune as output comes (`historyPruned`, or a prune of the rows under a reader at the
top), or from a fetch whose replay it kept under three quarters of (`judgeOlderFetch`: the
rows the attach asked for, `historyRowsAsked`, against the rows held before and after). The
oldest row held is then the top of the page, as the start of the history is: the page rests
there under the top bar, a pull springs back to the same row, Jump to bottom shows and works.
It is known per column count and forgotten after a clear.

`testOlderRowsAreNotAskedForOnceThePhonesCopyIsFull`, iPhone 17 Pro simulator, iOS 27.2: the
Mac holds 120,000 rows, the agent writes 120 a second, and flicks take the reader up and go on
at the top for 100 s.

| | Before | After |
| --- | --- | --- |
| fetches that asked for more rows than the copy holds | 24: 19,472 to 65,472 rows, replays of 1.33 to 4.48 MB, 0.4 to 0.7 s apart | 1: 17,966 rows, 1.23 MB (the copy kept 1,135 of the 1,890 rows it brought), then none |
| frames under a held still (a rebuild) | 633, 11.0 s | 45, 0.8 s |
| the page at rest above the prompt | its rows moved in 34 frames (up to 251 pt); 1,088 of 1,803 frames counted as other rows than it was on (the rebuilds, and the probe's own count, below) | 0 moved; 0 of 2,632 counted as other rows |
| the first row at the top, 6 s and one pull apart | 1,749 lines on (three rebuilds) | 888 lines on (one prune) |

A full copy drops its oldest page of rows for each page of new ones: 886 rows every 6.5 s here
(120 rows a second), every 15 s on a pair that was measured. A reader at the top stands on that
page, so with no touch every row on screen became one 888 rows further on (the next section).
The probe used to count every frame after such a prune as misplaced (1,662 of 2,187 frames at
rest in a run with no fetch for 32 s of them): Ghostty reports no count for a prune of the rows
the viewport stands in, so the probe's rows kept their old numbers. It is told now
(`rows-renumbered`).

### The oldest rows held were replaced under a reader at rest

Aziz, 2026-12-17, of the recording of the test above: "isn't there a viewport jump in the
terminal?" The first try left it as what a terminal at its scrollback limit does. Rows the copy
dropped cannot be shown again, so the output that would drop them waits instead
(`holdsForReader`): while a reader is within three of those pages of the oldest row, with the
copy full, for at most 6 MiB of output (105 s of this bench's agent, ten minutes at 10 KB a
second). The session is never paused for it. Over the limit the output goes on, and those rows
with it. Jump to bottom glides over the rows as they are, and what waited is then spread over
the frames of 2.5 s (48 rows a frame, or its share of the time left when that is more: 48 alone
took up to 30 s, and an agent that writes more never caught up), in the pieces the Mac sent it
(cut by size alone, a frame shows an agent's screen half drawn). A status bar tap asks for the
first rows as its glide starts, so the output waits from there. A typed key, the composer's Send,
a Clear (the phone's or the Mac's: `ESC[3J` in the output), a `reset` and a full-screen app's
start end the wait at once: what they print comes after the output held. (A draft the Mac pastes
itself does not go through the surface, and nothing brought the prompt into view after it.) Find
does not see held output until it goes on.

`testTheOldestRowsHeldStayUnderAReaderAtRestWhileAnAgentStreams`: 24 s at rest at the oldest row
(three pages of output), a pull, Jump to bottom, then a status bar tap and 10 s more. Without
the hold the rows under the page at rest were replaced 9 times.
`testAKeyASendAndAClearReachAReaderAtTheOldestRowsHeldWhileAnAgentStreams`: a key typed there
brings the page to the prompt with all that was held on screen within 1.5 s, a draft sent from
the composer brings the page there too, and a Clear leaves nothing above the prompt.

The same runs saw a following page go back up, 2 to 13 rows for one frame, in the seconds after
Jump to bottom (`followBackFrames`, 3 frames in two runs). The document's end is held while an
inline program erases and draws its live area again (`TerminalEndHold`), and that was let go
whenever the row count fell: also when the full copy dropped its oldest page, so a frame drawn
halfway through a redraw then ended rows higher. A dropped page is not a cleared screen
(`TerminalEndHold.pruned`).

### A hard fling into the first row left the page empty

Aziz, 2026-12-17, a recording of an idle Codex session on a phone (the session at the Mac's
grid, 136 columns): after quick repeated flicks up, the page was background from top to
bottom for 1.33 s (80 frames with no pixel changed), then the rows slid back in. The same
on a smaller scale at 16 s and 64 s of the recording.

It is the scroll view's bounce past the first row, where there are no rows to draw, not a
rebuild and not a missing frame. Measured with the flight recorder
(`-CmuxMobileTerminalLiveProbe rows`, below) on a simulator phone paired with a Mac app, a
real Codex session streaming in its terminal, flicks sent as touches:

| The page arrives at the first row at | UIKit's bounce past it | of a 608 pt band |
| --- | --- | --- |
| 4,600 pt/s | 357 to 364 pt | 59 to 60% |
| 6,700 to 7,000 pt/s | 330 to 342 pt | 54 to 56% |
| 8,800 to 11,200 pt/s | 298 to 459 pt | 49 to 76% |

The bounce lasts 0.38 to 0.45 s whatever the speed, and its size does not follow the speed
alone: of two flicks a second apart the second went further (388 to 459 pt against 298 to
326 pt). Every frame of every bounce held the right rows.

Not reproduced: the recording's whole page. Its flicks peak over 19,000 pt/s (the limit of
what its frames can show), its first row leaves the page, and the page then stands still for
1.33 s, which a bounce alone does not do. A finger that lands during a bounce holds the page
where it is; the touches sent here landed after the bounce had ended, so that is read from
UIKit's behaviour, not seen.

`TerminalTopBounce` bounds how far the rows are drawn from the edge. UIKit keeps the offset,
the bounce and its timing; past a quarter of the band everything in the scroll view is drawn
closer to the edge than UIKit has it, approaching 45% of the band and never reaching it. The
same flicks after it: UIKit's bounce 309 to 459 pt, rows drawn 221 to 239 pt (36 to 39%),
whatever the offset and whoever holds it. `TerminalTopBounceUITests` flicks a 400-row session
into its first row and fails when the rows are drawn past 45% (before: as far as UIKit's
bounce).

What goes with the rows: a touch on the lifted page (a long press, a link) is read where the
rows are drawn, the Mac grid's note follows them, and older rows that come under a lifted page
take the offset that draws every row where it was (the offset alone would drop them by the
lift in one frame). The scroll indicator is in the scroll view too: its track is set lower by
the lift, so the thumb stays between the bar and the composer (left alone, it rode up over the
bar for the bounce's 0.2 s). The bounce past the last row is as it was.

### A tap on the status bar left the page empty, then showed other rows

Aziz, 2026-12-21, a recording of a phone (iPhone 17 Pro Max, a Codex session of about 3,100
rows): from the last rows, a tap on the status bar. The page was its background from top to
bottom for 6 frames (100 ms), then about 12 frames of rows that were not where they belong,
and only then the first rows gliding in. Read from the recording: the scroll indicator
crosses its whole track in 0.4 s, 90 pt of a 614 pt track in the first frame, which is about
7,000 pt of the session.

It is UIKit's own scroll to the top. The terminal never took the tap, so the scroll view
animated its offset across the whole document. No frame of rows can be asked for, drawn and
placed at that pace, and the move is neither a finger nor a deceleration, so the frame on
screen did not go with the page (`surfaceTop`) either. No simulator run had tapped the status
bar: every check that reached the first row did it with flicks.

The fix: the screen answers `scrollViewShouldScrollToTop` and takes the page to the first row
the phone holds itself, the way Jump to bottom takes it to the last. `BottomGlide` became
`EdgeGlide`, with an edge. It asks for the frame of the first rows' page, waits for it to be
drawn (the page stays on the rows it shows meanwhile), moves the page to the lowest offset
that frame covers, and glides the rest (0.32 s, ease-out), no higher than the frame on
screen reaches. At its end the page reads at the first row and rows older than the phone
holds are asked for, as at the end of a fling into it. Reduce Motion takes the menu's Scroll
to Top (no glide). A full-screen app's page keeps UIKit's answer.

One frame serves the whole glide. The first version entered on a frame centred on the
glide's start and asked for the next one in the middle of the glide: the page came within
half a margin of that frame's edge, as a scroll does, in the glide's fastest part. One glide
in three then drew the new frame before it was placed (one frame of 2,540 with its rows
448 pt off, `fadb0d7`). `updateViewport` now asks for nothing while a glide to the first row
runs on a frame that covers the first rows' page.

A frame that does not come in 8 display frames (a replay, a busy renderer) ends the glide
where the page is; the landing then reads at the first row by name, and the page goes there
when its frame is drawn, as after the menu's Scroll to Top. A reset that lands inside the
glide's 0.4 s leaves the page reading where the glide was (`markReadingPosition`); the next
tap takes it up.

`TerminalStatusBarTapUITests`: a 3,000-row session following an agent's redraws, the status
bar tapped and Jump to bottom tapped, three times; no frame blank, none of other rows, and
the page at rest at the first row after each tap.

### The flight recorder for a real session

`-CmuxMobileTerminalLiveProbe rows` (DEBUG) turns `TerminalScrollProbe` on for the terminal on
screen, whatever it is attached to, and writes one line of JSON per display frame, stall of
the main queue (12 ms and over, with the timed steps that ran in it), timed step (2 ms and
over on the main thread, 6 ms off it), note and rebuild to `Documents/live-probe.ndjson`, a
new file at each launch, at most 256 MiB. `frames` leaves the frame's pixels unread; any other
value reads them. It keeps geometry and timings, no terminal text. The lines' `legTop` and
`surfY` are UIKit's page; `lift` is how much closer to the edge the rows were drawn. With it, 120 s of flicks at up to 22,000 pt/s through a streaming Codex
session: 0 display frames missed while a finger or a fling moved the page, at the phone's
grid (53 columns) and at the Mac's (108); the main thread 15% busy (a third of it the
recorder's own pixel read), Ghostty's renderer thread 0.5%.

### Not found on the simulator

- No scroll offset fighting auto-follow: a reader's rows never moved (0 of the 500 to 600
  frames a run spends resting on scrolled-to rows), and a drag or a fling is never touched by
  `applyScroll`.
- No relayout or redraw of the grid on the main thread per chunk: with the frame log on, the
  main thread's work per frame under the agent's flood is p95 1.2 ms while a finger or a fling
  owns the page, 0.3 ms while reading, 2.6 ms while following (the row read that places each
  frame, 1.1 ms p95). Output batches are coalesced to one per display frame.

## Open

- **Dropped frames in the slow part of a coast, on a phone.** Two things look alike in a phone
  recording: a finger that lands on a coasting page stops it and goes on at another speed, and
  a dropped frame lets the page land back on the curve UIKit coasts along (0.998 per ms),
  17 to 42 ms later. Sorted by that, the recording above has 13 drops, 19 catches and 5 that
  could be either; the one of 2026-12-21 (58 columns, output streaming) has 1, 10 and 2. No
  simulator run shows a drop (above). Where the page coasts undisturbed, over three
  recordings, about 13 drops are in 20 s below 1,800 pt/s and 1 is in 12 s above it. A fast
  coast draws the most rows, which speaks against the first suspect here, the size of a frame
  (17.8 megapixels at 108 columns). The counts are small, and the two recordings above also
  differ in columns, build type and output. What fits and is not proven: iOS lowers a ProMotion screen's rate as a scroll
  slows. While output streams, `scheduleOutput`'s link asks for the full rate; an idle session
  has nothing that does, and the idle recording has most of the drops. A recording of the same
  flicks in another app says whether they are the terminal's at all.

- **Older rows still come as one replay of everything held, and stop at what the copy holds.**
  A fetch is a new attach that writes every row again, so it takes longer the more the phone
  holds (240 ms at 3,300 rows, 420 ms at 8,100 on the fast fake link, 68 bytes a row: 1.2 MB
  at 17,000), and a reader gets no further up than the 8 MiB copy holds (about 17,000 rows of
  50 columns): the Mac's older rows are out of reach from the phone, and nothing on the page
  says so. The daemon can replay a window (`replay_history_start` with
  `attach-replay-history-window-v1`, PROTOCOL.md "Terminal history window": up to 10,000 rows
  from any row, with the rows left out above and between it and the screen); the phone does
  not ask for one. With it a fetch costs the same at any depth (a 4,000-row window is about
  270 KB here) and the copy never fills: what it needs on the phone is a session that keeps a
  window once the newest rows held pass a ceiling, and a page that holds a window and the
  screen with a gap between them.
- **A prune under a fast fling is not always counted.** One run of the case above had a prune
  0.7 s after a rebuild, the page flinging at 10,000 pt/s 5,400 rows down the copy: the screen
  counted none (`history-prune`), so its rows kept numbers 886 too high, and the probe saw
  other rows than it knew in the next 4 frames. Read from the code, not measured: a prune is
  counted only when the report before it was for the viewport the screen asked for
  (`TerminalHistoryPrune`), which a fling's may not be. The case reports a fling's own frames
  and does not assert them; the next run had none.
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
