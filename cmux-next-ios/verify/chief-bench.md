# The Chief conversation bench

A repeatable measure of the Chief conversation (the iMessage-style screen: `ChiefConversationScreen`
over `ConversationViewController`, `ConversationStore` and the phone's SQLite history). It answers four
questions with numbers: does anything hitch, does anything on screen move that should not, does memory
stay under a fixed cap however long the conversation is, and how fast are open, scroll and streaming.

## What runs

| Piece | File | Job |
|---|---|---|
| Bench Chief | `CmuxMobileKit/Sources/CmuxMobileChief/Bench/ChiefBenchBackend.swift` | A `ConversationBackend` with a history of any length (each message is a function of its number and a seed, so it holds nothing), replies that stream at a chosen rate, many at once, and bursts of messages in one turn |
| Runner | `Bench/ChiefBenchRunner.swift` | Runs the UI test's commands inside the app: open, close, stream, burst, scroll, type, begin and end a phase |
| Recorder | `Bench/ChiefBenchRecorder.swift` | Measures each phase, once per display frame |
| Transcript hooks | `Packages/iOS/CmuxConversation/Sources/CmuxConversationUI/ConversationViewController+Bench.swift` | Where each bubble is drawn (presentation layers), and how far each update moved the bubbles on screen |
| UI test | `UITests/ChiefBenchUITests.swift` | The scenarios; real touches for flings and the keyboard |
| Summary | `scripts/chief-bench.py` | Pools runs, prints the before/after table, checks the targets |

All of it is DEBUG only. The screen, the store, the layout and the SQLite history are the shipped ones.

## Run it

On a simulator slot (see [docs/ios-iterate.md](../../docs/ios-iterate.md)):

```bash
scripts/ios-live/ios-live lease take
scripts/ios-live/ios-live test test ui=ChiefBenchUITests video        # every scenario
scripts/ios-live/ios-live test test ui=ChiefBenchUITests/testReading  # one
python3 cmux-next-ios/scripts/chief-bench.py --check after=artifacts/ios-live-test/ID
```

Before and after: run the same command at the base (`ios-live test --ref SHA ...`) and at the head, on
the same slot, and give both to the script:

```bash
python3 cmux-next-ios/scripts/chief-bench.py before=artifacts/ios-live-test/BASE after=artifacts/ios-live-test/HEAD
```

`TEST_RUNNER_CMUX_CHIEF_BENCH_HISTORY=100000` changes the history's length (default 20,000).

`bodies=long` in `CMUX_MOBILE_CHIEF_BENCH` makes the history a working conversation's: each of Chief's
messages is a report of 120 to 350 words (a bold opening, a list with bold labels, a link, a line of
inline code, one in seven with a table), styled by the steps the Mac's messages take (links, bold,
tables), and one in three of mine is a paragraph with a list. A report is a screen or more tall on an
iPhone, so a page of 50 is about 40,000 pt. The default history is mostly one-liners.

`away=N` makes the server's copy of every Nth message not the reader's differ from the one the phone's
history holds (a tapback of the reader's, as one made on the Mac while the phone was away), so the
server's copy of a page read from the phone's history has rows to change.

To drive it by hand, launch a DEBUG build with `CMUX_MOBILE_CHIEF_BENCH=history=20000`,
`CMUX_MOBILE_CHIEF_BENCH_CHANNEL=/tmp/NAME` and `-cmux-mobile-demo chief-bench`, append JSON commands to
`/tmp/NAME.cmd` (`{"id":1,"op":"open"}`) and post the Darwin notification
`dev.cmux.mobile.chief-bench.command`.

### By hand on a phone: pressure

Nothing outside the app can drive the bench on a real phone (the command file is a path on the
simulator's host). `pressure=` makes the bench Chief drive itself instead: replies come one after
another (typing dots, then the message) and more messages arrive on a timer, from launch until the
app ends, while you scroll, type and open the keyboard yourself.

```sh
xcrun devicectl device process launch --device UDID --terminate-existing \
  --environment-variables '{"CMUX_MOBILE_CHIEF_BENCH":"history=20000,pressure=1"}' BUNDLE_ID
```

| Level | Replies in flight | Each reply | Next reply after | Other messages |
| --- | --- | --- | --- | --- |
| `pressure=1` (a lively chat) | 1 | about 60 words, 2 s of typing dots | 4 s | 1 every 9 s |
| `pressure=2` (busy) | 1 | about 120 words, 2 s | 1 s | 5 every 5 s |
| `pressure=3` (the bench's bulk case) | 4 | about 200 words, 1 s | 0.4 s | 40 every 5 s |

Reply lengths vary from 40% to 160% of the level's. `streams=`, `words=`, `wps=`, `restMs=`, `burst=`
and `burstEveryMs=` change one number of a level (`pressure=1,burst=0`: replies only). For that launch
the bench Chief is the Chief tab's conversation, on a signed-in phone too: the Mac's Chief and the
Cloud Chief do not replace it, it posts no alerts, and it keeps its own history on the phone (never
the real Chief's). Open the app again the usual way and the real Chief is back. Leave `fresh=1` out
on a phone you use: it removes every kept Chief history at launch. A DEBUG build only.

**What the phone did.** A simulator has a Mac's processor and a 60 Hz display, so it cannot say
whether a phone dropped a frame. Under pressure on a device the bench's recorder runs in ten-second
stretches and appends each as one JSON line (the phase as in a bench result, the time, whether the app
was active, the device) to `Library/Caches/chief-pressure.jsonl` in the app's container
(`ChiefBenchPressureLog`). `log=2` also keeps the main thread's call stacks of the newest stretch that
ran late (`chief-pressure-stacks.txt`, as `chief-bench.py --stacks` reads them; the sampler costs a
little, so it is off by default), `log=0` writes nothing, and a simulator writes nothing unless
`log=1` is given. Nothing is drawn and nothing leaves the phone. Copy it out with:

```sh
xcrun devicectl device copy from --device UDID --domain-type appDataContainer \
  --domain-identifier BUNDLE_ID --source Library/Caches/chief-pressure.jsonl --destination OUT
```

Chief's conversation is the Chief tab's root. The bench waits on Workspaces (the UI test launches with
`-cmux-mobile-tab workspaces`, so the app has not built the conversation yet), `open` shows the Chief
tab and `close` goes back to Workspaces. Before the tab became the conversation, `open` pushed it over
the Home list and `close` popped it: the open phases of runs from before that change measured a push,
and `open-again` a screen built anew.

### On a phone: the real conversation

The bench Chief is not the person's conversation: theirs has photos, videos, a history synced to the
phone and a link to a Mac. To see what holds the main thread there, use the app's own monitor, in a
DEBUG build (a dev build, not TestFlight): Settings > Developer > Performance > **Performance
Monitor** on, use Chief, come back and tap **Share Recording**. The file
(`cmux-performance-DATE-TIME.json`) is what the monitor's dashboard reads: one sample a second for
the last ten minutes (`fps`, `hitchMs`, `worstFrameMs`, `lateFrames`, `stalls`, `stallMs`), an event
with its stack for every hold of the main thread of 25 ms or more (`events`, kind `stack`), and
every hold from 12 ms up added by what did the work and by what began it (`causes`, `roots`: count,
total and longest ms, the longest one's stack). A display that held with no hold of the main thread
in the same second was not the app's main thread (the render server, or the system).

2026-12-14: Aziz's recording of his own Chief on a 120 Hz iPhone held the display 50 to 67 ms every
0.3 s while he flung into older messages. `ChiefBenchLongHistoryUITests` did not reproduce it on a
simulator: with pages of 50 long messages landing 0.45 to 0.7 s apart, no frame of `long-walk-older` used
more than 5.6 ms of main thread (a landing's own update: 2.2 ms at most), and of the phases with
landings only one frame passed 8.3 ms, at the phase's start. The bench Chief has no pictures, and
his has: each page read the pictures the phone holds on the main thread, inside the one lock a
picture just read from the Mac was written under, with every kept file counted after it
(`PreviewCopyCache`). That wait is gone (`KeptCopiesReadWaitTests`); whether it was his holds, the
recording above from his phone is what says.

## Scenarios

| Test | Phases |
|---|---|
| `testOpen` | `open-cold` (first open, 20,000 messages), `open-again` (the tab left and shown again: the tab keeps the screen), `open-kept` (relaunch: kept rows show, the server's page lands 1.5 s later) |
| `testHistory` | `fling-older`, `fling-newer` (real flings), `deep-older` (200 pages up, 10,000 messages), `deep-rest`, `deep-fling`, `deep-newer` (60 pages back down, read from the phone's history), `newer-fling`, `return-newest` |
| `testStreaming` | `stream-one` (400 words at 200 words/s), `stream-bulk` (12 replies at once at 600 words/s), `burst-follow` (20 bursts of 50 messages, 10 a second), `after-rest` |
| `testReading` | The reader is in history: `burst-reading`, `stream-reading` (holding still), `stream-flinging` (flinging while 8 replies stream and messages burst) |
| `testKeyboard` | `keyboard-open`, `composer-grow` (four lines typed), `keyboard-stream`, `keyboard-close` |
| `testStates` | Screenshots only: empty, short, long, a reply on its way, many at once, keyboard up, in history; light and dark |

A reply on its way shows as the conversation's typing dots and then as its message. Chief's live
frames (the reply's text as it is written, the run's steps) still arrive and the bench Chief sends
them every display frame, but nothing draws them: the streaming reply bubble and its status line
were removed (2026-12-09), so the `stream` phases measure what those frames cost with nothing on
screen for them, and the reply landing.

`ChiefConversationBoundUITests` is the short form that runs as the flow `chief-conversation-window-bounded`
(FlowSuite): 44 pages up a 6,000 message conversation until the newest side leaves memory, bursts and
streams under the still reader, back down through the phone's history, the jump to the newest message, and
the tab left from far up and shown again (the reader is where they were).

`ChiefBenchPressureUITests` launches with `pressure=3` and sends no stream or burst command: the Chief
drives itself, as it does by hand on a phone (above). Its phases are `pressure-follow` (a reader on the
newest message) and `pressure-reading` (a reader holding still in history, judged like `burst-reading`).

`ChiefBenchLongHistoryUITests` reads up a long working conversation (`bodies=long`, pages 250 ms away
as over a link): `long-fling-older` (real flings: long bubbles shown for the first time),
`long-walk-older` (a reader faster than the pages, two screens a display frame: 15 pages land under a
moving transcript, each 250 ms after it is asked for, about 0.7 s apart), `long-walk-newer` (back down over rows in memory), `long-rest`, and
after a relaunch `long-walk-kept` (up again: 20 pages about 0.45 s apart, the first ones from the phone's
history, some a display frame after the one before), and after one more relaunch
`long-walk-kept-away` (`away=5`: the server's copy of every fifth message not the reader's has a
tapback the phone's history does not, as after a stretch away, so the server's copy of each page read
from the phone changes rows above the reader: the transcript's update for it took 5 ms at most, and
its frame 8.6 to 12.1 ms of main thread with 1,000 messages loaded, 2026-12-14). Read its page
landings with the trace: a frame whose `msgs` grew is a landing.

`ChiefBenchTopTapUITests` taps the status bar, twice a launch: from the newest message, and from where
the first tap's pages left the reader. The tap goes to the top of what is loaded and no further; the page
above is asked for once the scroll is there and lands with every row where it was. Phases `top-tap`,
`top-tap-again` (pages land at once, inside the last frames of the system's scroll animation) and
`top-tap-waiting`, `top-tap-waiting-again` (pages 700 ms away: the spinner waits on screen). Judged by
`topRestShiftMax` and `topRestLostFrames`.

`ChiefComposerGlassUITests` is not a bench scenario: it reads the screen's pixels along the composer's
field, on the newest message and with the reader a little way up, in dark and light. The field is glass
as Messages' is, so a bubble that ends behind it shows through (two levels along the field), and the
plain background gives one. Run it on iOS 26 too (`--runtime 23F77`): there the field draws its own
surface over the plain dark background, and must not while messages are behind it.

## What is measured

Per phase:

- **Frames**: display-link intervals (`p50`, `p95`, `p99`, `max`), hitches and the hitch time ratio
  (`hitchMsPerSecond`). On a simulator these swing with the host's load.
- **Main thread per frame**: CPU time the main thread used between frames, and the time it spent past the
  frame's budget per second, at 60 Hz and at 120 Hz (`cpuLate60MsPerSecond`, `cpuLate120MsPerSecond`).
  This is the app's own work, which the host's renderer does not change: the number to compare.
  The UI test harness's own time is taken out of each frame (`cpuHarnessMs` says how much, a traced
  frame's `xct` which): a UI test drives the app through a library loaded into it, which reads the
  screen before each touch and follows every animation to its end, on the main thread. A finger does
  neither. The sampler below knows that library's code by its address range; a frame's harness time
  is the share of its samples with the library on the stack, of the time since the last frame.
  Before this (2026-12-10) that library was on the stack in 35 to 48% of a fling's busy samples, and
  16 of the 23 ms of the frame that ended the keyboard's dismissal were its animation-ended hook.
  A UI test also turns accessibility on in the app, and every change to the transcript is then
  broadcast to the runner: the accessibility framework on the stack counts as the harness's time
  too, only while the harness's library is loaded (2 to 12% of the busy samples of the phases that
  land messages or pages). No assistive technology and no test: nothing is broadcast. A VoiceOver
  user pays for that broadcast, and the bench does not measure it.
- **The host** (`hostWaitMsPerSecond`, `hostPerformanceShare`; a traced frame's `wait` and `p`): CPU
  time is the app's own work only on a machine that runs it at once and on a fast core. A simulator's
  host is shared. While it builds for somebody else, the app's threads wait for a core, or run on an
  efficiency core at a fraction of the speed, and the same work reads two or three times as long (one
  commit's first status-bar tap, 2026-12-10: 12 ms in its longest frame on a quiet host, 66 ms on one
  running three builds, with frames 134 ms apart that held 35 ms of main thread). The kernel keeps
  both figures for the process: how long its threads were ready to run without a core (ms per second
  of the phase), and the share of its CPU time that ran on performance cores (`ChiefBenchHostLoad`).
  They are reported, never judged: a late frame on a busy host is still a miss, and the figures say
  which run to repeat.
- **Late frames** (`lateFrames`): each frame that took more main-thread time than a 60 Hz frame has:
  when, how long, the interval it closed, whether it was the phase's response, the host's two figures
  for that frame, and the call stacks the main thread was sampled in during it (the first twelve late
  frames of a phase; the four most sampled stacks, sixteen functions deep), with the functions that were
  on the stack longest during it (`on`: each counted once a sample wherever it stood in the stack, the
  run loop and other plumbing left out), so a frame made of many small pieces still names what it was
  doing. `chief-bench.py --late` prints them, and `--check` does when a target is missed.
- **Response** (`cpuLeadMs`, `cpuLeadLate60Ms`, `cpuLeadOver60Frames`): the phase's frames up to the
  first one that shows something moved (a row, the offset, the composer, an update; in a phase that
  opens the conversation, the first frame that shows it), at most the phase's first second. A traced
  frame says whether it was one (`lead`).
- **Software drawing** (`softwareDrawMsPerSecond`): main-thread time per second spent drawing SwiftUI
  content in the app instead of handing layers to the render server, from the stack samples below. Text
  that changes inside an animation is cross-faded this way, every frame of the fade. It should stay near 0:
  the live reply's text (drawn until 2026-12-09) cost 41 ms/s of it while a reader flung through
  history under streaming replies, until its words replaced each other at once.
- **Layout shift**, in points:
  - `readerShiftMax`: the largest distance one transcript update moved a bubble for a reader who was not
    following the bottom. Read from the layout before and after the update, so it is exact.
  - `stillShiftMax`, `stillShiftSum`: movement between two frames while nothing may move (the reader is
    in history with no finger down and no scroll in flight, or the phase is an open or a rest).
    `offscreenShiftMax` is the same while less than 5% of the screen is inside the window (the first
    frames of a push), which no reader sees.
    `scrollTailMax` is a fling's last step: the scroll view takes it and clears its flags in one turn, so
    the first frame with no finger and no coasting still shows it (one pixel as a rule, more after a
    dropped frame). It counts there only when the frame before was under a finger or coasting, no
    transcript update ran in the frame, and every row moved together by the distance the scroll's offset
    did; anything else in that frame is a still shift.
  - `rigidShiftMax`: rows moving against each other in one frame.
  - `flightJumpMax`: a step in a coasting scroll that neither neighbouring frame explains (a page landing
    off its place).
  - `topRestShiftMax`, `topRestLostFrames`, `topRestFrames`: after the transcript first came to the top
    of what is loaded with no finger down (a status-bar tap's scroll ending there), every later frame is
    held against the rows that were on screen in that one: the furthest any of them was from its place,
    and the frames in which none of them was on screen. The page above lands in those frames and may
    move nothing. Before the fix (2026-12-10) the system's scroll animation still had frames to run: it
    wrote its own offset after each landing, the screen showed the top of the new page, and that asked
    for the next one, a page every other frame. Such a frame shares no row with the one before it, so
    frame-to-frame movement (`stillShiftMax`) reads 0 there; the lost frames are what catch it.
    A page that arrives at once can land in the frame of the scroll's last step, so no frame shows the
    top without it; then the rows are those of the last frame within a point of the top, each where
    that step puts it (`ChiefBenchTopRest`).
  - `followJumps`: updates that moved a following reader's rows without an animation.
    `screenLandings` are counted apart: arrivals taller than the screen, which land with the newest
    message at rest and no motion by design (`ConversationArrivalMotion`).
- **History edge**: `edgeFrames` (frames that showed the loading row: the reader out-ran the window) and
  how long each page took to land.
  `deep-older` holds its reader on that edge for 200 pages, and 11 of them move rows (`readerShifts`, up
  to 143 pt): a reply among the window's first rows whose quoted message is in the page not loaded yet
  shows no quote, and gains it when that page lands, moving the rows under it. A message does not carry
  the one it quotes, so only the page can bring it; the phase is not judged for it. A traced phase
  writes one `"shift"` line per update that moved a reader (the row, from where to where, the change),
  which is how this was found.
- **Memory**: `phys_footprint` at the start, the peak and the end; the most messages the store's window
  held (`messagesMax`), rows, measured layouts, and messages the kept-history cache holds in memory
  (`keptMax`).
- **Open**: from the push to the first frame with rows in place (`openMs`).
- **Behind**: `behindAtEnd`, the messages the bench Chief had sent that the store did not hold yet when
  the phase ended. A transcript that keeps up ends every rest at 0.
- **Where the time went**: `sectionsMs` and `sectionCalls`, the main thread's time per section (a batch
  of store events, each store observer by the line that added it, the transcript's rebuild, build, diff,
  apply and batch, the kept-history save, a live frame, and on open the screen's and the transcript's
  `viewDidLoad`, first reload and cell warm-up). `chief-bench.py --sections` prints them. A traced
  phase's lines carry each frame's own (`sec`: its six longest sections, in ms; sections nest, a
  rebuild holds its batch), so a late frame says what it was made of.

A phase can also write every frame as a JSON line (`trace`): the attachment
`chief-bench-trace-<scenario>-<phase>`.

Every phase also leaves the main thread's call stacks, sampled every 2 ms while it was busy
(`ChiefBenchStackSampler`, arm64): the attachment `chief-bench-stacks-<scenario>-<phase>`, folded stacks
with a sample count each. `chief-bench.py --stacks FOLDER` prints, per phase, the functions most often on
the stack and the ones the samples ended in. It answers what the sections cannot: time in a layout pass, a
Core Animation commit or a SwiftUI update that follows a transcript update. The simulator step's
`profile` option records every process for the whole run, and its trace of a bench run could not be
exported (2026-12-06), so the bench carries its own sampler.

## Targets

| What | Target | Held by |
|---|---|---|
| A row under a reader who is not scrolling | moves at most 0.5 pt | the test fails |
| The rows on screen when a status-bar tap's scroll came to the top of what is loaded | stay on screen, at most 0.5 pt from their place, the page above landing included | the test fails |
| Messages in the window, and in the kept-history cache's memory | at most the cap, in every phase (`windowCap` + `windowSlack`, `keptCap` in the result's `limits`) | the test fails |
| Main thread past the frame budget at 60 Hz | at most 5 ms/s (`held to 5` in the table) | `chief-bench.py --check` |
| Frames that took more main-thread time than a 60 Hz frame has, outside a response | none (`late frames`; Aziz, 2026-12-10: "0 hitches") | `chief-bench.py --check` |
| Open | at most 400 ms to rows in place | `chief-bench.py --check` |
| The answer to a jump to the newest message, and to the keyboard coming up or going away | at most 100 ms of main thread before anything moves (`response ms`) | `chief-bench.py --check` |
| Hitch time ratio on the host | reported | never asserted (the host's load) |

A phase that begins with one action (`open-cold`, `open-again`, `open-kept`, `return-newest`,
`keyboard-open`, `keyboard-close`) answers it before anything moves: the screen is built, the newest
rows are measured, UIKit brings its keyboard up. That is a wait, not a hitch in something moving, so
it has its own target (the open's 400 ms, 100 ms of main thread for the others) and `held to 5` and
`late frames` leave it out. Every other phase is held to both as they are.

The response is the phase's frames until the first one that shows something moved (`cpuLeadMs`), as
the recorder marks them. Until 2026-12-10 it was the phase's one longest turn, wherever that fell.
The keyboard takes two (the turn that takes focus, 37 ms on a simulator slot, then the system's that
builds the keyboard, 56 ms; the composer first moves in the second one's frame), so the first read
as lateness in something moving while nothing moved yet; and a long turn in the middle of a phase
would have been left out as its "response". A result from before carries no `cpuLead*`: the old rule
stands for it.

An open's response ends with the frame that shows the conversation, its commit included
(`ChiefBenchOpenResponse`, 2026-12-12). A switch to the tab that kept the conversation is one stretch
of work in two parts: the turn that puts the kept views back in the window, then UIKit's update of
that refresh, which lays out, renders and commits. The recorder's frame callback can run between
the two and found the conversation in the window there. One commit read two ways in two runs: a
response frame of 68.1 ms and nothing late; or a response frame of 55.8 ms, an open of -7 ms (the
callback had been waiting since before the request) and the commit's 18.4 ms as a late frame after
the response. So a frame whose timestamp is before the request does not show the open, and the
response ends with the frame after the first that does. `open-again` from before that date can carry
one late frame that is this commit.

`other pages' bodies` counts the SwiftUI body passes of the Workspaces page (its screen, list, rows
and each row) while the phase ran, and `otherPages` in the result holds every count the list probe
kept. Chief is the screen in every phase, so each pass is work inside a frame of the conversation
for a page nobody sees. The opens have a few (the page is left by the tab switch); a pass anywhere
else wants a reason. It is listed, not held to a target: the list still settles for a few seconds
after launch in some runs (three passes in `top-tap`, one run of 2026-12-12, cause not found).

The frame in which a status-bar tap's scroll begins shows a whole screen of new rows. On the iOS 27.2
simulator the display stands still for 72 to 98 ms there, and the main thread takes 11 to 38 ms of
processor time in that interval: most of the interval is a wait inside the system's drawing, where
each row's text layer waits for its buffer (QuartzCore's `CABackingStoreDeleteBuffer` and
`CABackingStoreGetFrontTexture` in the phase's stacks, 28 to 54 ms of samples), with the main thread
not running. `late frames` counts the frame only when its processor time passes 16.7 ms; `hitch ms/s`
carries the wait. Whether a phone waits there too is not measured.

Tried and taken out again (2026-12-13): drawing only two rows' text, and what fits in half a display
frame, per turn of the main thread while the transcript moves, and the rest in the next frame. The
frame's processor time fell to 3 to 9 ms, the display's 74 to 83 ms did not change, one of two
recorded taps showed a screen of bubbles without their text for a frame, and the whole bench's totals
did not improve (0 and 2 late frames in two quiet runs, 4 and 20 in two runs on a busy host, against
3, 2, 6 and 0 without it). Drawing the text without `drawsAsynchronously`, and keeping text layers
in a few sizes so buffers are reused, were tried in single runs and were worse (5 late frames in
`top-tap`; a 424 ms interval).

`main late` is a rate over the phase's frames (`cpuSeconds`, first frame to last), and the phase's
`seconds` is its wall time, which also holds the commands that begin and end it (5.0 s against 3.7 s
in an open). Until 2026-12-10 the script took the response turn out of `rate × seconds`, which left
time that was never late: an open whose only late frame was its response turn read 27.5 ms/s after
that turn. The result now carries the total (`cpuLate60Ms`) and its span, and the turn is taken out
of the total. For older results one late frame (`cpuOver60Frames`) is the turn itself, and with more
the old figure stands as an upper bound.

The test fails only on what no host changes. Frame times are compared by the script, same host, before
and after.

## The scroll indicator

The transcript holds a window of the conversation (about 1,500 messages at most), so the system's scroll
indicator shows the reader's place in the window: it jumps when a page lands and when the far side is
trimmed, and its length is the window's, not the conversation's. The app draws its own bar
(`ConversationScrollKnob`, on by default; the system's stays behind the developer switch
`conversation.knob` and under VoiceOver) from a model of the conversation as reached since it opened
(`ConversationScrollKnobModel`): from the oldest message a window has held to the newest. It opens
counting the rows shown, so the bar starts long, and each older page reached makes it shorter and
drops it back, as the system's does in Messages. History the phone holds from an earlier run counts
when it is reached, like a page from the server (until 2026-12-14 the model counted all of it from the
start, with row heights kept in the history file; Aziz: "I don't want us to prematurely make the scroll
indicator be a reflection of the list from the very top"). Its rule: the bar moves when the reader
scrolls and when a page not reached before lands above; never because the window changed.

### How it is measured

Launch with `CMUX_CONVERSATION_KNOB_PROBE=1`. Every candidate model then runs beside the one drawn, on
the same rows, and the recorder samples each one's bar (top and length on its track) every display frame.
Every transcript update is bracketed and named for what it did:

| Event | What changed | The bar may move |
|---|---|---|
| `trim-older`, `trim-newer` | The window dropped its far side | no (0.5 pt) |
| `page-older-known`, `page-newer-known` | A page reached before in this opening came back | no (0.5 pt) |
| `page-older-new` | A page not reached before landed above | yes: the conversation reached grew |
| `live`, `live-below` | A message arrived at the newest end (in the window, or below a window far up) | as the system's does |
| `in-place` | A row changed height | by that row's change |
| `jump` | The reader jumped to the newest message | yes |

Per phase and model (`knob` in the result): `events` (count, largest move of the top, largest change of
the length, by name), `stillTopMax` / `stillLengthMax` (frames where nothing scrolled and nothing was
applied), `backward` (scroll frames in which the bar moved against the scroll), `stepErrorMax` (the
bar's step in a scroll frame against the step its own travel gives for the rows' move), and
`leapFrames` / `leapErrorMax` for frames in which the rows moved more than 1,000 pt (the bench's own
teleports; no finger does that, so they are counted apart). A phase begun with `"trace": true` also
writes every frame (each model's bar, the bar on screen, the system's) as the attachment
`chief-bench-trace-SCENARIO-PHASE`.

### Scenarios

| Test | What runs |
|---|---|
| `ChiefScrollKnobUITests/testTheIndicatorHoldsStillWhileTheWindowMoves` | 6,000 messages: 3,000 up (the newest side leaves memory), back down through the phone's history, up again through pages sent a second time, real flings, the jump |
| `…/testTheIndicatorCountsOnlyTheConversationReached` | A relaunch over 2,200 messages an earlier run read: the bar counts the rows shown since it opened, each older page reached adds to it (never longer, the system's own bar while every row reached is held), and it does not grow back when the window lets its newest side go |
| `…/testTheBarIsTheSystemsBar` | A conversation held whole (40 messages: a long bar; 400: the shortest bar), light and dark: at every stop from the first message to the newest the app's bar and the system's are in the same place and the same size, within 0.5 pt; both show after a flash and go |
| `…/testARealFingerDragsTheIndicator` | A long press on the bar and a drag: the transcript follows, the bar stays under the finger |
| `…/testAFingerOnTheIndicatorReachesRowsNotHeld` | The bar dragged to places whose rows the window does not hold: pages land until the place is reached; dragged to the end: the newest message |
| `ChiefScrollKnobDeepUITests/testTenThousandMessagesUpAndBack` | The first scenario on 20,000 messages, 10,000 up and back |
| `ChiefScrollKnobTourUITests` | Real flings through page-ins with the app's bar and with the system's, light and dark, recorded (`video`) |

The first five are the flows `chief-scroll-indicator-whole-conversation` and `chief-scroll-indicator-reached-so-far`.

### The models tried

Largest move of the bar's top across a change of the window alone (`trim-*`, `page-*-known`), in points,
on one simulator run (iPhone 17 Pro, iOS 27.2); the bar may move 0.5.

| Model | The bar's place | 6,000 messages, 3,000 up and back | 20,000 messages, 10,000 up and back |
|---|---|---|---|
| `held` | The system's: the place in the rows held | 49.80 | 55.41 |
| `mean` | Messages outside the window × the mean height of the rows held (the Workspaces list's way) | 3.49 | 1.52 |
| `heights` | Every measured height as it is now; the rest at the running mean | 0.10 | 0.01 |
| `extent` | The system's place over content padded above and below the window, the padding changed by exactly what leaves and comes back (a spacer's arithmetic) | 0.12 | 0.26 |
| `anchored` (drawn) | Each message has one weight for the session, fixed when first met (measured in the window, else an estimate set once for messages that arrived below a reader far up); the place is the weight above the screen over the weight outside it; a row first measured at the top of a page is weighed again when its neighbours land | 0.08 | 0.02 |

`mean` moves because the mean changes whenever rows come and go; `heights` because its estimate for
what it has not measured keeps moving. `extent` holds as still as `anchored`, but it was measured as
arithmetic only; drawing it means changing the content's height under the reader at every page and
trim. `anchored` is exact at both ends, and changes no layout.

While nothing scrolls, every model's bar is still (0.000 pt), and none ever moved against a scroll.
`anchored`'s step in a real scroll frame differs from the step its travel gives by at most 0.001 pt
where heights were measured.

### What the system's bar does (measured frame by frame on iOS 27.2)

- 3 pt wide, 3 pt from the edge, on whole pixels; at least 36 pt long; its length is the track less 6 pt
  times the scroll view's height over the content plus the adjusted insets (the room under the header
  and the composer counts in both).
- A finger's scroll shows it at once at full opacity; it starts to go 1.0 s after the scroll rests and
  is gone in 0.25 s.
- `flashScrollIndicators` fades it in over about 0.47 s, starts its going about 1.0 s after the flash
  began, and fades it out over about 0.47 s.

The app's bar copies each of these, and `testTheBarIsTheSystemsBar` holds the place and size to them.
