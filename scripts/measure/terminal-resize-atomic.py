#!/usr/bin/env python3
"""For each display frame: does each terminal pane's size agree with what its terminal shows, while panes are split,
closed and zoomed? Counts the frames where it does not, for each key, on a bench app.

A split, a close, a zoom and an unzoom show in ONE commit and then move for about 100 ms (a Core Animation motion,
`PaneCommitMotion`). A terminal whose size changes in that commit must show a picture of its new size in that
commit's frame. This script counts the display frames in which a terminal still shows a picture of another size, or
still waits for a frame of its new size, and the frames in which a pane has no terminal picture at all.

What it runs (one launch, each run in a workspace of its own, closed at the run's end):
  column  one terminal; Shift-Cmd-D --splits times (--gap-ms from key to key), a settle, then Cmd-W until one pane
          is left. Each key is one act. --split-verb splitRight: the splits are Cmd-D, each pane beside the others.
  zoom    two terminals, one above the other; Shift-Cmd-Enter (zoom), a settle, Shift-Cmd-Enter (unzoom). If the key
          changes nothing the act is made by `action.run toggleSplitZoom`, and its row says so (`by`).
          --split-verb splitRight puts the second terminal beside the first: then a zoom changes the first one's width.
  zoom-type    (by name only) two terminals, a shell at a cleared prompt above; --repeats times: one printable key
          (`x`) at rest, then the zoom key and the same key 60 ms after it, a settle, the unzoom key and the key 60 ms
          after it, a settle. Before the take the script checks that `debug.key` types into the terminal (the shell
          must run a function whose name the 4 keys spell); if not, the run fails with those words. `typing` in the
          report: for each typed key `key_to_glyph_ms`, from the MOVIE (the first frame in which the last ink of
          the prompt's row, the cursor, is a cell to the right; the movie's own frame times; `cells_first_changed_ms`
          = the first frame in which those cells changed at all), `probe_contents_ms`, the app's own
          mark for that key (TypingLatencyProbe's CSV row, joined by the key's time: the launch has
          CMUX_NEXT_TYPING_PROBE; not with --stress), `motion_end_after_type_key_ms` (where the motion of the zoom
          ended: its change's frame and its layout span) and `glyph_after_motion_end_ms`; p50 and max for `rest`,
          `zoom`, `unzoom`. `cells_changed_before_the_key`: the motion itself changed those cells between the zoom key
          and the typed key, so that key's glyph time can be the motion's. The launch's cursor does not blink.
  zoom-stream  (by name only) the stream program above, a shell below; --repeats zooms and unzooms. `stream` in the
          report: the longest time with no new picture of the stream in each act (key to final frame) and at rest, by
          the movie (`movie_gap_ms`: rows of the middle of the stream's rect that changed; a motion that moves the
          picture changes them too) and by the trace (`trace_gap_ms`: the terminal's Ghostty frame counter went up).
  key-resize   (by name only) two terminals side by side, --program on the left with the focus; --repeats presses
          of Ctrl-Shift-L (--gap-ms from key to key), a settle, then as many of Ctrl-Shift-H. Each press is one act.
  divider-drag (by name only) the same two terminals; --repeats times the divider between them is dragged 160 points
          to the right in 0.5 s and, a settle later, back (`debug.mouse`, one request for each step, at the films
          script's rate; the button stays down until the last step). Each stroke is one act, from its first step:
          it has `stroke_ms` and no `reply_ms` (no own turn).
  window-resize (by name only) the same two terminals; --repeats times the window's bottom-right corner is dragged 160
          points to the left in 0.5 s and, a settle later, back: the button goes down on the corner, one `debug.mouse`
          request for each step, and up, so AppKit's own live resize reads the events (as window-resize-feel.py
          drags it). Each stroke is one act with `stroke_ms`; a stroke the window did not follow fails the take.
          In all three a pane's rect changes in each frame of its move (the app lays it out at each tick), so each frame
          is judged as a frame of its own, and `blank_frames` says what the program showed while it had not redrawn.
  create-split (by name only) one terminal; the maker key Ctrl-` (a new terminal tab) --creates times, --create-gap-ms
          from key-down to key-down (a held key's repeats), each on a call of its own, then Shift-Cmd-D one gap after
          the last. The split is the one pane act. `creates` in the report: each create's send time and how long the
          app took to answer it, and `unanswered_at_the_split`, the creates that the app had not answered when the
          split key went.
The terminals that exist before the acts run --program:
  shell      the person's shell at its prompt, with about 12 lines above it (`ls`, `pwd`, a line that wraps;
             --wrapped-lines N: N numbered lines of 321 characters, for a film of the reflow);
  eraser     a program on the PRIMARY screen that, at each SIGWINCH, writes ESC[2J ESC[3J ESC[H and paints its whole
             screen --repaint-ms later (as Claude Code does);
  altscreen  the same program on the alternate screen (ESC[?1049h);
  stream     a program that prints a numbered line each 2 ms;
  editor     vim (no vimrc, no swap file) on a file of 200 numbered lines of 321 characters: a real full-screen
             program on the alternate screen, which repaints in its own time when its size changes;
  pager      less on the same file.
The program of eraser, altscreen and stream is a Python file that this script writes into a temporary folder. The
panes that the acts make are shells.

The sources, and their limits:
  keys    `debug.key`, one call for each key-down (the `one-key` form of pane-motion-films.py `send_keys`): a real key
          event on the app's own queue, in a window that need not be key; the app never takes the keyboard. The
          key's time is this script's clock at the send (`clock()`: the Mac's uptime), which is the clock of the
          trace (`t0_s`, CACurrentMediaTime): `clock` in the report says how far each trace's first tick is from the
          script's clock at its `trace_start` (a check of that, not a correction). `reply_ms` is how long the call
          took: the app ran the key in that time. The app's reply has no time of its own, so `key_to_*` are from the send.
  frames  `debug.motion` `trace_start` with `at: "commit"`: at each tick of the window's display link, what the last
          Core Animation commit before it left: each pane host (ScreenContentView+MotionSample.swift) and each shown
          terminal (TerminalSurfaceView+MotionSample.swift: the layer's rect, the size in pixels of the IOSurface that
          it shows, the presenter's state, the host frame). These are MODEL values: a pane's rect changes in one frame,
          and the motion after it is the render server's. So the trace does not show the motion's end; its length is
          the app's own record (`debug.motion` `start`/`stop`: the `layout` span that starts in the act's time,
          `motion_ms`; 2 keys whose motions the app made one span leave the second act with none).
          A frame's time is its tick's time plus one interval: the display has the commit before a tick at the next
          refresh at the earliest (one frame of doubt).
          `trace_start` always gets `rescan: true`: an app that has it finds its samplers' views again at each tick,
          so a terminal made after the start is in the trace; an app without it ignores the word and LISTS ONLY THE
          TERMINALS THAT EXIST AT THE TRACE'S START. `column` finds out which after its splits (it reads the running
          trace: did the terminal rows grow?) and `trace_mode` in each run says it: `rescan` = one trace, each
          terminal judged in each act; `two traces` = the splits' trace judges the first terminal only
          (`terminals_judged` in each row) and a second trace, started after the splits, has the closes; then
          `new_pane_empty` is NOT MEASURED (the movie's `new_pane_first_ink` is still there).
  rows    a terminal row has 15, 16, 17, 19 or 20 values. 15: an older app. The row ends at `host frame`. 16: an app
          with the newer trace and without the fix. The 16th value is `covered`. 17: the fixed app. The 16th value
          is `covered` and the 17th is `commit waits`. 19: an app whose resizes wait for no program. A row of 17
          and 2 more values, `ahead of grid presents` and `ahead of grid longest ms` (below). 20: one older
          measurement build with an output pause. It has 5 pause values after `host frame`, and no `covered` and no
          `commit waits`. A row of another length is read as a row of 15.
  ahead   the 18th and 19th values of a row of 19, each terminal's own and cumulative: the frames of a new size that
          showed while that size's own grid still waited for its display refresh (the app sends a terminal one grid
          per refresh), so the size showed before its PTY had the grid, and the longest time from such a frame to the
          next grid that went. Each act has `ahead_of_grid_presents` and `ahead_of_grid_longest_ms` (the longest so
          far, at the act's settled frame); `totals.ahead_of_grid` has the sum and the longest, and the run's line
          says FLAG when the longest is over the trace's frame time (one refresh). It fails no take. Rows of 15, 16,
          17 or 20 values: NOT MEASURED.
  covered the 16th value of a row of 16 or 17, 0 or 1. It is 1 while the terminal's own layer is hidden: an unzoom
          shows the pane's LAST picture, at its old size, in the terminal's place for the whole motion. Then the
          size in the row is not what the screen shows. Each act has `covered_frames` and `wrong_picture_frames`
          (below). Rows of 15 or 20 values: NOT MEASURED.
  waits   the 17th value of a row of 17, `commit waits`: for each terminal, how many layout changes so far waited
          one frame tick more than their first for this terminal's own frame. Each act has `wait_taken` and
          `wait_ticks` (below), and `totals.wait_taken` has, for each act type (split, close, zoom, unzoom),
          `wait_taken_acts` of `acts`. Rows of 16 values: NOT IN THIS APP (that app has no such wait). Rows of 15
          or 20 values: NOT MEASURED.
  pauses  only rows of 20 values have them (an app with TerminalOutputPause): output paused, pauses begun, ended at
          the limit, ended by a key, refused. Then each act has `pauses` (for each terminal: frames, ms,
          `end_after_motion_end_ms`, `ended_within_one_frame_of_the_motion_end` by the act's layout span) and each
          run `pauses.counters` (each counter's change over the run). A run with a pause that ended at the limit has
          `pauses.flag` and FLAG in its line; it does not fail. Rows of 15, 16 or 17 values: NOT MEASURED. An app
          whose rows have 16 or 17 values has no pause.
  main    `debug.hangs`, the app's main-thread watchdog: each time the main thread did not answer for its threshold
          (50 ms; --hang-threshold-ms sets CMUX_NEXT_HANG_THRESHOLD_MS at the launch) or more. Each act has
          `main_stalls`, `main_stall_max_ms`, `main_stall_frames` (the stalls that overlap its key-to-settled time).
          A stall under the threshold is in no record: it shows in `busy` and as `dropped_frames`.
  busy    a trace sample may have `busy`: the ms that the app's main run loop was awake since the sample before it
          (each pass of the loop, not only that frame's work). Each act has `main_ms_per_frame` (below). Each run
          has `main_ms_per_frame_rest`: the same for the frames outside each act's window (before the first key
          and after each settled frame; the typed keys of zoom-type are in them). `totals` has both, over the
          frames of each act together and of each run together. A sample after missed ticks has the time of all of
          them. An older trace has no `busy`: NOT MEASURED.
  stress  --stress [N] (1500): before the scenarios the app is launched and loaded as large-session-bench.py loads
          its large arm (its `Arm`: `cmux dev stress-mock seed` with --stress-agents mock Codex chats, lane chat
          workspaces up to N, then `stress-mock run`: the chats take turns while the scenarios run). `stress` in the
          report: the workspaces that the app lists, the mock agents that run, the load average before the launch,
          after the seed and after each scenario, the seconds of launch and seed. The mock is --mock, or the built one
          of the large-session cache; this script compiles nothing.
  movie   `debug.motion` `record_start`: the display as the window server composites it. Used only for `blank_frames`.
  host    what else ran on the Mac. A build beside a take makes its timings void, and nothing else keeps a record of
          it. Before the first key and after the last settle the take has the load averages (`os.getloadavg()`) and
          the wall clock (`started_at`, `ended_at`: epoch seconds, and a UTC string). Between them a thread reads,
          each --host-sample-s (3) seconds, the 1-minute load and how many processes named xcodebuild, swift-build,
          swift-frontend, swiftc, cargo or rustc run (`ps -Aco comm=`, one call for each sample, no shell). The
          thread stops with the take, also when the take fails. `host` in each run: load_before, load_after,
          load_max, samples, build_samples (the samples with such a process), builds (the most of each name),
          first_build_at_s and last_build_at_s (from the take's start). Each act has `build_beside`: a sample in
          its key-to-settled time had a build process (the nearest sample before the key counts too). A run with
          build_samples above 0 has `void_for_timings` and VOID FOR TIMINGS in its line. It does not fail. A take
          of before this record: host NOT RECORDED.

For each display frame and each pane in the window (a terminal belongs to the pane whose wanted terminal rect has
the nearest top-left or bottom-left corner; the wanted rect is the pane's content rect less the header and the edges
that the first frame at rest shows):
  size_mismatch  one of: the presenter's state is `request` (a new size waits for its frame); the terminal's LAYER
                 is not the size that its pane wants (more than 1 point off: on the app of 2026-12-07 the layer keeps
                 its old size while the request waits); the shown IOSurface's size in pixels is not the layer's size
                 times the backing scale (more than --tolerance-px off). The row has the frames of each
                 (`request_frames`, `layer_mismatch_frames`, `px_mismatch_frames`).
  empty_pane     a pane that shows has a terminal row whose IOSurface is 0 (before its first frame).
  kept_off_top   a pane that shows has a terminal that keeps another size than its pane wants (`request`, or its layer
                 is off) and that layer's top-left corner is more than 1 point from the top-left corner of the rect
                 its pane wants it at: the old picture is not where its pane's content starts (`kept_off_top_frames`).
                 A pane's content rides its pane's top-left corner while the pane moves, so a picture kept through a
                 zoom must read 0 (the take of 2026-12-08: a kept picture on the bottom edge of its zoomed pane read
                 empty_pane_frames 0 while the pane's upper half showed no text). A resize that keeps a terminal's
                 bottom edge for a refresh (its cursor on its last row) reads above 0 by design.
For each split, its new pane (the pane that no frame before the key has):
  new_pane_empty_frames, _ms   from the first frame in which the pane shows to the first frame in which its terminal
                 row has a picture (IOSurface not 0) of its layer's size; NOT MEASURED when the trace has no row of it;
  new_pane_first_ink_frames, _ms   (movie) from the same frame to the first display frame, not before the motion's
                 end, with 40 pixels or more of ink in the pane's terminal rect (`new_pane_ink_at_motion_end`: it was
                 there at once). `totals.new_pane_empty` has p50 and max of each over the splits.
For each act, from the frames between its key and the next key (--act-window-ms at most):
  key_to_change_ms    the key to the first frame whose pane rects are not those of the frame before the key;
  lag_frames, lag_ms  the consecutive frames with a size mismatch from that frame on (`cut_by_next_key` when the
                      next key came before it ended);
  size_mismatch_frames (each frame with a mismatch in the act's window), mismatched_terminals, empty_pane_frames;
  covered_frames      the frames of the act's window in which a judged terminal of a pane is covered;
  wrong_picture_frames  the frames with a size mismatch or a covered terminal, each counted once: the screen did not
                      show the terminal at its pane's size. Rows of 15 or 20 values: covered_frames is NOT MEASURED,
                      wrong_picture_frames is size_mismatch_frames, and `wrong_picture_note` says so. A covered
                      frame is no size mismatch and no lag: size_mismatch_frames, lag_frames and key_to_settled_ms
                      mean what they did;
  key_to_settled_ms   the key to the first frame after which no rect changes and no pane has a mismatch or is empty;
  wait_taken, wait_ticks  true when `commit waits` of a judged terminal is higher in the settled frame than in the
                      last frame before the key that has that terminal, and the sum of those increases. A terminal
                      that the act made counts from 0. Rows of 16 values: NOT IN THIS APP. 15 or 20: NOT MEASURED;
  motion_ms           the app's `layout` span of the act (first frame to rest);
  key_to_final_ms     the later of key_to_settled_ms and key_to_change_ms + motion_ms (`final_by` says which);
  dropped_frames      display frames that the trace missed from the key to the settled frame (an interval of more
                      than 1.5 times the median interval);
  main_ms_per_frame   p50, p95 and max of `busy` over the frames from the key to the settled frame (the window of
                      dropped_frames), and `frames`, how many had it. `main_ms_per_frame_values` has the value of
                      each frame, so that runs can be pooled. A percentile is a value of the list, the one at its
                      rank (p50: the lower middle one). No `busy` in the trace: NOT MEASURED;
  blank_frames        (with a movie and ffmpeg) the display frames in which the region of the first terminal (the
                      program's) has less than 25% of the density of non-background pixels that it had at rest,
                      before the first key of its trace (`blank_judged_frames`: the frames that had a movie frame and
                      the region). The movie's frame of a display frame is the newest one at that frame's tick plus
                      2 intervals (one frame of doubt each way). Without ffmpeg: `NOT MEASURED`, and the movie stays.
A run fails with the app's words, never with a zero, when: the app refuses a key; the pane count that the app's layout
gives after a burst is not +1 for each split, -1 for each close (the zoomed panes: 1, then 0); the pane rects do not
change in the trace after a key; the pane count of a trace does not change by the sum of its acts. A key whose change
shows in the window of the next key (it came while the motion before it ran) has `pane_count_in_its_window` in its row.

  terminal-resize-atomic.py --app "<cmux DEV tag.app>" [--scenario column|zoom|all] [--program shell|eraser|altscreen|stream|editor|pager]
      [--repaint-ms 40] [--gap-ms 200] [--splits 7] [--runs N] [--host-sample-s 3] [--app-env KEY=VALUE ...]
      [--appearance light|dark] [--reduce-motion] [--split-verb splitRight] [--wrapped-lines N] --out DIR
  terminal-resize-atomic.py --app APP --scenario zoom-type|zoom-stream [--repeats 5] [--settle-ms 700] --out DIR
  terminal-resize-atomic.py --app APP --scenario key-resize|divider-drag|window-resize [--program altscreen|editor|pager] [--repaint-ms 0|40|200]
      [--repeats 5] --out DIR
  terminal-resize-atomic.py --app APP --scenario create-split [--creates 20] [--create-gap-ms 30] --out DIR
  terminal-resize-atomic.py --app APP --stress [N] [--stress-agents 200] [--mock PATH] --scenario ... --out DIR
  terminal-resize-atomic.py --attach TAG_OR_SOCKET ...   an app that already runs (BenchApp has no attach: this is
      the socket alone; the script launches nothing, quits nothing, and closes only the workspace that it made)
  terminal-resize-atomic.py --analyze TAKE.json          the numbers again from a take's files, no app; it writes
      the run's part of <scenario>-<program>.json again when that file is beside the take
  terminal-resize-atomic.py --compare LABEL=DIR [LABEL=DIR ...] [--compare-out FILE.json] [--compare-md FILE.md]
      no app: the reports of earlier runs, side by side (below)

--compare: each DIR is an --out folder of earlier runs. Its reports are found in it and in its subfolders (a JSON
file with `runs` and a scenario of this script; takes, traces and movie frame files are not read). It prints one
GitHub table for each scenario that has a report (column, zoom, zoom-type, zoom-stream). --compare-md writes the
same text and --compare-out the same cells as numbers.
  rows     the cases, in this order: shell, alt screen, eraser 40 ms, eraser 200 ms, stream (an eraser with another
           repaint value is `eraser N ms`, with none `eraser`; an alt screen with a repaint that is not 40 ms is
           `alt screen N ms`). A report of a --stress run is a case of its own, next after the same case without
           it, with ` stress` after its name. `column` has a row for the splits and a row for the closes of each
           case, `zoom` a row for the zooms and a row for the unzooms (by each act's `change` and label; acts
           that say neither are a row `other acts`). `zoom-type` and `zoom-stream` have one row for each case.
           `key-resize`, `divider-drag`, `window-resize` and `create-split` have one row for each program case, its acts
           together.
  columns  one group for each label, in the order given: runs, acts, frames, wrong-size frames
           (size_mismatch_frames) and their mean and max per act, covered frames, wrong-picture frames, lag frames
           p50 / max, wait taken (the acts with `wait_taken` of the acts whose trace has the counter, as `3/14`),
           blank frames (of the judged frames) and their mean and max per act, dropped frames, own turn ms
           p50 / p95 / max, key to change ms p50 / max, key to final ms p50 / worst (its max), main ms per frame
           p50 / p95 / max, main stalls (count, max ms). Own turn ms is each act's `reply_ms`: how long the key's
           call took. The app ran the key's own turn in that time, so it is an upper bound: the call itself is in
           it. `column` also: new-pane empty ms and new-pane first ink ms p50 / max (splits; `n/a` in a row of
           closes: a close makes no pane). `zoom`, `zoom-type` and `zoom-stream` also: covered frames per unzoom,
           mean and max (`n/a` in a row of zooms: only an unzoom has a cover). `zoom-type` also: key to glyph ms
           p50 / max at rest, in zoom, in unzoom. `zoom-stream` also: the stream's longest gap p50 / max in the
           acts and at rest, by the movie and by the trace. In `zoom-type` and `zoom-stream` a row has zooms and
           unzooms together, and its wait taken has one count for each (`zoom 2/5, unzoom 0/5`).
  pooling  the runs of one case under one label are pooled, from each report file of it: counts are summed, and a
           percentile is of the pooled values of each act (or of each frame, each typed key, each run's rest).
           A report that keeps only its own p50 and max of a value gives a cell with `pooled_from_run_summaries`
           (` *` in the table): its p50 is the lower middle of the runs' p50, its p95 and max are the largest of
           theirs, and none is a percentile of the pooled values.
  NOT MEASURED  a value that a label does not have (no report of the case, no act of the row, a report made before
           the value was, a trace without it). Never 0, never blank. Wrong-picture frames of rows with no
           `covered` value are the wrong-size frames, with `covered NOT MEASURED` beside the number. Wait taken of
           an app whose rows have 16 values is NOT IN THIS APP.
  host     a line for each label, before the tables: how many of its runs are clean, how many are void (a build
           ran beside them), how many have no record of the host, and the highest load that a run saw. A void run
           is in no timing cell (lag frames, wait taken, own turn, key to change, key to final, main ms per frame,
           main stalls, new-pane ms, key to glyph, the gaps): a cell with no other run says `VOID (build beside)`.
           Its counts (wrong-size, covered, wrong-picture, blank and dropped frames, and those per act) are kept,
           and the cell is marked `under load`. A run whose report has no `host` (an older take) is in the timing
           cells, and they carry `host NOT RECORDED`: they are not known to be clean.
Exit 0 = the table; 3 = not run (a word that is not LABEL=DIR, a DIR that is no folder or has no report).

Out: <out>/<scenario>-<program>.json (`runs`: each with `acts`, `totals`, `traces`; `totals` of all runs), and for
each run <name>.mov, <name>.mov.frames.json, <name>.trace.json (and <name>.trace2.json: the closes) and
<name>.take.json (`<name>` = <scenario>-<program>, with `-<N>ms` for a --repaint-ms that is not 40 and `.run<N>` from
the second run), and one `TERMINAL-RESIZE-ATOMIC` line for each run. Exit 0 = numbers for each run; 1 = a run failed
(its reason is printed and in the report); 3 = not run.
"""
import argparse, collections, csv, importlib.util, json, os, plistlib, shutil, statistics, subprocess, sys, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
PROGRAMS, SCENARIOS = ("shell", "eraser", "altscreen", "stream", "editor", "pager"), ("column", "zoom")
# The real full-screen programs: each on the alternate screen, each repainting in its own time at a new size.
REAL_PROGRAMS = {"editor": "vim -u NONE -i NONE -N -n", "pager": "less"}
RESIZE_SCENARIOS = ("key-resize", "divider-drag", "window-resize")  # two terminals side by side whose sizes change; no pane is made or closed
PROGRAM_SCENARIOS = RESIZE_SCENARIOS + ("create-split",)  # the by-name scenarios that run --program, as column and zoom do
MORE_SCENARIOS = ("zoom-type", "zoom-stream") + PROGRAM_SCENARIOS  # asked for by name only: `all` is column and zoom
NOT_PANE_ACTS = ("type", "create")  # an act's `kind` that changes no pane: a typed key, a new tab
CREATE_CHORD = "ctrl+`"  # create-split: the maker key (a new terminal tab in the pane)
SPLIT_CHORD, SIDE_SPLIT_CHORD, CLOSE_CHORD = "cmd+shift+d", "cmd+d", "cmd+w"
GROW_CHORD, SHRINK_CHORD = "ctrl+shift+l", "ctrl+shift+h"  # key-resize: the keys of the films script's P11
DRAG_PX, DRAG_STROKE_S = 160, 0.5  # divider-drag, window-resize: how far a stroke takes the divider or the corner, and in how long
LEAD_S, TAIL_S = 0.6, 0.5
TYPE_AFTER_S, TYPED_KEY = 0.060, "x"  # zoom-type: the printable key, and how long after the zoom key it is sent
MOCK_PATHS = ("~/large-session/cache/large-session-mock-target/release/cmux-mock-codex",)  # a built mock of --stress, if --mock is not given
NOT_MEASURED = "NOT MEASURED"
# The program of `eraser`, `altscreen` and `stream`. argv: mode, repaint ms, the file that it makes when its first
# picture is written.
FIXTURE = r'''import os, select, signal, sys, time
mode, repaint_ms, ready = sys.argv[1], float(sys.argv[2]), sys.argv[3]
out = sys.stdout
def picture(serial):
    try:
        size = os.get_terminal_size(1)
        cols, rows = size.columns, size.lines
    except OSError:
        cols, rows = 80, 24
    lines = []
    for row in range(rows):
        head = f"{row:03d} {mode} {cols}x{rows} paint {serial} "
        lines.append((head + "".join("#=@%&*+"[(row + i) % 7] for i in range(max(0, cols - len(head)))))[:cols])
    return "\x1b[H" + "\r\n".join(lines)
if mode == "stream":
    open(ready, "w").close()
    count = 0
    while True:
        count += 1
        out.write(f"{count:08d} a line of the stream fixture of terminal-resize-atomic, one each 2 ms\n")
        out.flush()
        time.sleep(0.002)
reader, writer = os.pipe()
os.set_blocking(writer, False)
def resized(*_):
    try:
        os.write(writer, b"w")
    except OSError:
        pass
def end(*_):
    out.write(("\x1b[?1049l" if mode == "altscreen" else "") + "\x1b[?25h\n")
    out.flush()
    sys.exit(0)
signal.signal(signal.SIGWINCH, resized)
signal.signal(signal.SIGTERM, end)
signal.signal(signal.SIGINT, end)
out.write(("\x1b[?1049h" if mode == "altscreen" else "") + "\x1b[?25l\x1b[2J" + picture(0))
out.flush()
open(ready, "w").close()
serial, due = 0, None
# poll(), not select(): select refuses a descriptor at or above FD_SETSIZE (tests/test_lint_no_select_select.py).
poller = select.poll()
poller.register(reader, select.POLLIN)
while True:
    got = poller.poll(None if due is None else max(0, int((due - time.monotonic()) * 1000) + 1))
    if got:
        os.read(reader, 4096)
        out.write("\x1b[2J\x1b[3J\x1b[H")
        out.flush()
        due = time.monotonic() + repaint_ms / 1000
    elif due is not None:
        serial, due = serial + 1, None
        out.write(picture(serial))
        out.flush()
'''


class RunFailed(RuntimeError):
    """A run that gives no numbers: the reason has the app's own words."""


# ---------------------------------------------------------------------------------------------------------------------
# The numbers, from a trace and the acts' times. No app here: `--analyze` and the test call this part alone.

def pane_rows(sample):
    """The pane hosts of one frame that are in the window: {pane id: its rects}. The app keeps the panes of a
    workspace that is not shown far out of the window (x about -100000): those are no panes of the take."""
    panes = {}
    for row in sample.get("panes") or []:
        if len(row) < 18 or abs(float(row[7])) > 20000 or abs(float(row[8])) > 20000:
            continue
        shown = [float(v) for v in row[1:5]]
        panes[str(row[0])] = {"shown": shown, "alpha": float(row[5]), "host": [float(v) for v in row[7:11]],
                              "content": [float(v) for v in row[14:18]], "terminal": None,
                              "shows": float(row[5]) > 0 and shown[2] > 1 and shown[3] > 1}
    return panes


def rest_insets(samples):
    """Where a terminal's layer is in its pane's content rect at rest, from the first frame that has a terminal in a
    pane: (x, y, the width that it is narrower by, the height that it is lower by): the pane's header and edges."""
    for sample in samples[:60]:
        found = []
        for row in sample.get("terminal") or []:
            if len(row) < 15 or row[13] == "request":
                continue
            x, y, w, h = (float(v) for v in row[0:4])
            for state in pane_rows(sample).values():
                fx, fy, fw, fh = state["host"]
                if state["shows"] and fx <= x + w / 2 <= fx + fw and fy <= y + h / 2 <= fy + fh:
                    cx, cy, cw, ch = state["content"]
                    found.append((x - cx, y - cy, cw - w, ch - h))
        if found:
            return tuple(statistics.median(values) for values in zip(*found))
    return (0.0, 0.0, 0.0, 0.0)


def frame_state(sample, scale, tolerance_px, insets=(0.0, 0.0, 0.0, 0.0)):
    """One display frame: ({pane id: its rects, its terminal row and the verdicts}, the signature of the rects of the
    panes that show, the count of terminal rows that belong to no pane). `want` is the rect that the pane wants its
    terminal at (its content rect less `insets`). A terminal belongs to the pane whose `want` has the nearest top-left
    or bottom-left corner (a terminal that waits keeps its old size at an edge of its pane), within 6 points; else to
    a pane that has its centre and no terminal yet. Each pane has one terminal at most. Two panes that share a corner
    (a zoom of the upper of two stacked panes: the zoomed pane lies over the other until its motion ends, and their
    bottom-left corners are one point) are told apart by the size: the terminal goes to the pane whose `want` is
    nearest its own size. (Before, the order of the rows chose: the take of 2026-12-08 gave each of the two terminals
    to the other's pane and counted 17 frames of two wrong sizes in a zoom that showed none.)"""
    panes = pane_rows(sample)
    terminals = [row for row in sample.get("terminal") or [] if len(row) >= 15]
    near, far = [], []
    for state in panes.values():
        cx, cy, cw, ch = state["content"]
        state["want"] = (cx + insets[0], cy + insets[1], cw - insets[2], ch - insets[3])
    for index, row in enumerate(terminals):
        x, y, w, h = (float(v) for v in row[0:4])
        for pane, state in panes.items():
            want = state["want"]
            corner = abs(x - want[0]) + min(abs(y - want[1]), abs(y + h - want[1] - want[3]))
            if corner <= 6:
                near.append((corner, abs(w - want[2]) + abs(h - want[3]), index, pane))
            fx, fy, fw, fh = state["host"]
            if fx - 2 <= x + w / 2 <= fx + fw + 2 and fy - 2 <= y + h / 2 <= fy + fh + 2:
                far.append((abs(x - want[0]) + abs(y - want[1]) + abs(w - want[2]) + abs(h - want[3]), index, pane))
    taken = set()
    for *_, index, pane in sorted(near) + sorted(far):
        if index in taken or panes[pane]["terminal"] is not None:
            continue
        panes[pane]["terminal"] = terminals[index]
        taken.add(index)
    for state in panes.values():
        row = state["terminal"]
        state["request"] = bool(row) and row[13] == "request"
        state["px"] = bool(row) and row[4] > 0 and row[5] > 0 and (
            abs(row[4] - float(row[2]) * scale) > tolerance_px or abs(row[5] - float(row[3]) * scale) > tolerance_px)
        state["layer"] = bool(row) and state["shows"] and (abs(float(row[2]) - state["want"][2]) > 1 or abs(float(row[3]) - state["want"][3]) > 1)
        state["no_picture"] = bool(row) and state["shows"] and (row[4] <= 0 or row[5] <= 0)
        state["mismatch"] = state["request"] or state["px"] or state["layer"]
        # A terminal that keeps another size shows its old picture: at its pane's top-left corner, or off it.
        state["off_top"] = bool(row) and state["shows"] and (state["request"] or state["layer"]) and float(row[2]) > 0 and float(row[3]) > 0 and (
            abs(float(row[0]) - state["want"][0]) > 1 or abs(float(row[1]) - state["want"][1]) > 1)
        # After `host frame`: nothing (a row of 15 values), `covered` (16), `covered` and `commit waits` (17), or the
        # 5 values of an app with TerminalOutputPause (20: output paused, then 4 counters). `covered` and `waits` are
        # None when the row does not have them.
        values = len(row) if row else 0
        state["covered"] = bool(row[15]) if values in (16, 17, 19) else None
        state["waits"] = int(row[16]) if values in (17, 19) else None
        # The 18th and 19th values of a row of 19: the presents of a size before its PTY had the grid, the longest ms.
        state["ahead"] = (int(row[17]), float(row[18])) if values == 19 else None
        state["paused"] = values == 20 and bool(row[15])
        state["pause_counters"] = [int(v) for v in row[16:20]] if values == 20 else None
    signature = tuple(sorted((pane, *state["shown"], *state["host"]) for pane, state in panes.items() if state["shows"]))
    return panes, signature, len(terminals) - len(taken)


def guess_scale(samples):
    """The backing scale, from the frames themselves: the most common whole ratio of a terminal's shown pixels to its
    layer's points (1 or 2). 1 when no terminal shows."""
    seen = collections.Counter()
    for sample in samples[:120]:
        for row in sample.get("terminal") or []:
            if len(row) >= 6 and row[4] > 0 and float(row[2]) > 0:
                seen[max(1, round(row[4] / float(row[2])))] += 1
    return float(seen.most_common(1)[0][0]) if seen else 1.0


def trace_frames(trace, take):
    """(the samples, their tick times in ms, the median interval, the scale, the state of each frame)."""
    samples = [s for s in trace.get("samples") or [] if isinstance(s, dict) and "t" in s]
    times = [float(s["t"]) for s in samples]
    gaps = [b - a for a, b in zip(times, times[1:]) if b > a]
    interval = statistics.median(gaps) if gaps else 0.0
    scale = float(take.get("scale") or guess_scale(samples))
    tolerance = float(take.get("tolerance_px") or max(1.0, scale))
    insets = rest_insets(samples)
    return samples, times, interval, scale, [frame_state(sample, scale, tolerance, insets) for sample in samples]


PAUSE_COUNTERS = ("begun", "ended_at_limit", "ended_by_key", "refused")
INK_PIXELS = 40  # a new pane has its first ink when this many pixels of its terminal's rect are not ground
COVERED_NOT_MEASURED = (f"covered was {NOT_MEASURED} (this app's terminal rows have no `covered` value): "
                        "wrong_picture_frames is size_mismatch_frames alone")
NOT_IN_THIS_APP = "NOT IN THIS APP"  # `commit waits` of an app whose terminal rows have 16 values: it has no such wait


def spread(values, digits=1):
    """{"n", "p50", "max"} of the values that are numbers, or None."""
    values = sorted(v for v in values if isinstance(v, (int, float)))
    return {"n": len(values), "p50": round(values[(len(values) - 1) // 2], digits), "max": round(values[-1], digits)} if values else None


def frame_spread(values, digits=2, count="frames"):
    """{"p50", "p95", "max", "frames"} of the values that are numbers (the main-thread ms of some frames), or
    NOT MEASURED when there is none. A percentile is a value of the list, the one at its rank (p50 as `spread` has it).
    `count`: the name of how many there are (`n` for values that are of acts)."""
    values = sorted(v for v in values if isinstance(v, (int, float)))
    if not values:
        return NOT_MEASURED
    at = lambda percent: round(values[(percent * len(values) + 99) // 100 - 1], digits)  # noqa: E731
    return {"p50": at(50), "p95": at(95), "max": round(values[-1], digits), count: len(values)}


def act_type(row):
    """`split`, `close`, `zoom` or `unzoom`, by the act's `change` and its label; None when it says neither."""
    label = str(row.get("label") or "")
    if row.get("change") == 1 or label.startswith("split"):
        return "split"
    if row.get("change") == -1 or label.startswith("close"):
        return "close"
    return "unzoom" if label.startswith("unzoom") else "zoom" if label.startswith("zoom") else None


def waits_of(rows):
    """The acts that took a wait, for each act type: {type: {"wait_taken_acts", "acts", "wait_ticks"}} over the rows
    whose trace has `commit waits` (`acts`: those rows). No such row: NOT IN THIS APP when each row says so, else
    NOT MEASURED."""
    found = {}
    for row in rows:
        if isinstance(row.get("wait_taken"), bool):
            one = found.setdefault(act_type(row) or "other", {"wait_taken_acts": 0, "acts": 0, "wait_ticks": 0})
            one["wait_taken_acts"] += int(row["wait_taken"])
            one["acts"] += 1
            one["wait_ticks"] += row.get("wait_ticks") or 0
    return found or (NOT_IN_THIS_APP if rows and all(row.get("wait_taken") == NOT_IN_THIS_APP for row in rows) else NOT_MEASURED)


def ahead_of(rows):
    """`totals.ahead_of_grid` over the rows that have the count: {"presents", "longest_ms"}, or NOT MEASURED."""
    have = [row for row in rows if isinstance(row.get("ahead_of_grid_presents"), int)]
    if not have:
        return NOT_MEASURED
    return {"presents": sum(row["ahead_of_grid_presents"] for row in have),
            "longest_ms": round(max(float(row["ahead_of_grid_longest_ms"]) for row in have), 2)}


def ahead_words(found, frame_ms):
    """`totals.ahead_of_grid` in a line: the presents, the longest time, and FLAG when it is over one refresh."""
    if not isinstance(found, dict):
        return str(found)
    over = isinstance(frame_ms, (int, float)) and found["longest_ms"] > frame_ms
    return f"{found['presents']} presents, longest {found['longest_ms']} ms" + (f" FLAG: over one refresh of {frame_ms} ms" if over else "")


def waits_words(found):
    """`waits_of` in words: `split 3/14, close 0/13` (the acts that took a wait of the acts of the type)."""
    return ", ".join(f"{name} {one['wait_taken_acts']}/{one['acts']}" for name, one in found.items()) if isinstance(found, dict) else str(found)


BUILD_NAMES = ("xcodebuild", "swift-build", "swift-frontend", "swiftc", "cargo", "rustc")  # a build beside a take: its timings are void
HOST_NOT_RECORDED = "host NOT RECORDED"  # a take of before the script kept a record of the host
VOID, UNDER_LOAD = "VOID (build beside)", "under load"  # --compare: the timings and the counts of a run with a build beside it


def build_beside(samples, lo, hi):
    """Did a build process run beside the time from `lo` to `hi` (the script's clock, seconds)? By the host's samples
    in that time and by the nearest one before it."""
    near = [sample for sample in samples if lo <= sample["t_s"] <= hi]
    before = [sample for sample in samples if sample["t_s"] < lo]
    return any(sample.get("builds") for sample in near + ([max(before, key=lambda sample: sample["t_s"])] if before else []))


def host_report(host, rows):
    """`host` of a run's report, from the take's record of the host (`Take.run`: the load and the wall clock before
    the first key and after the last settle, and the samples of `HostWatch` between them). HOST_NOT_RECORDED, in
    words, for a take that has none. When no sample has a list of the processes, `build_samples` and `builds` are
    NOT MEASURED."""
    if not isinstance(host, dict):
        return f"{HOST_NOT_RECORDED}: the take has no record of the host (a take of before the script kept one)"
    samples = [sample for sample in host.get("samples") or [] if isinstance(sample, dict) and isinstance(sample.get("t_s"), (int, float))]
    listed = [sample for sample in samples if "error" not in sample]
    built = [sample for sample in listed if sample.get("builds")]
    loads = [value for value in [sample.get("load") for sample in samples] + [(host.get(key) or [None])[0] for key in ("load_before", "load_after")]
             if isinstance(value, (int, float))]
    builds, start = {}, host.get("started_s")
    for sample in built:
        for name, count in sample["builds"].items():
            builds[name] = max(builds.get(name, 0), count)
    since = lambda sample: round(sample["t_s"] - start, 1) if isinstance(start, (int, float)) else None  # noqa: E731
    out = {**{key: host.get(key) for key in ("started_at", "started_at_utc", "ended_at", "ended_at_utc", "sample_s", "load_before", "load_after")},
           "load_max": max(loads) if loads else NOT_MEASURED, "samples": len(samples),
           "build_samples": len(built) if listed else NOT_MEASURED, "builds": builds if listed else NOT_MEASURED,
           "first_build_at_s": since(built[0]) if built else None, "last_build_at_s": since(built[-1]) if built else None,
           "build_beside_acts": [row.get("label") for row in rows if row.get("build_beside")]}
    if samples and not listed:
        out["error"] = f"no sample has the processes: {str(samples[0].get('error'))[:200]}"
    return out


def host_state(run):
    """A run of a report by its `host`: `clean` (no build process in a sample), `void` (a build ran beside it: its
    timings are not the app's alone) or `not recorded` (no `host`, or no sample with the processes)."""
    host = run.get("host")
    if not isinstance(host, dict) or not isinstance(host.get("build_samples"), int):
        return "not recorded"
    return "void" if host["build_samples"] > 0 else "clean"


def analyze(trace, take, ink=None):
    """The rows of the pane acts of one trace. `trace`: the app's `trace_stop` report. `take`: `acts` (each with
    `sent_s`, the script's clock at the key's send; `change`, the pane count's change that the act must make;
    `motion_ms`, the app's span of it, or None; an act with `kind: "type"` or `"create"` is no pane act and has no row here),
    `scale`, `tolerance_px`, `act_window_ms`, `program_pane`, `stalls` (the watchdog's records: `start_s`,
    `duration_ms`). `ink`: None, or a function (frame index, pane id) -> (the pixels of the pane's terminal rect that
    are not ground in the movie, the rect's pixels), or None. Returns {"acts", "stats", "failures"}.

    A frame's time is its tick's time plus one interval: the tick's sample is what the last commit before the tick
    left, and the display has that at the next refresh at the earliest. So a key's first frame is the first tick
    later than the key less one interval, and the frame before it is the last picture of before the key.

    A sample's `busy` (the main run loop's ms since the sample before it) is the main time of its frame: each act has
    that of the frames from its key to its settled frame, and `stats` has that of the frames in no act's window."""
    samples, times, interval, scale, states = trace_frames(trace, take)
    failures = []
    if len(samples) < 10 or not interval:
        return {"acts": [], "stats": {"frames": len(samples)}, "failures": [f"the trace has {len(samples)} frames"]}
    mismatch = [any(p["mismatch"] for p in panes.values()) for panes, _, _ in states]
    kinds = {kind: [any(p[kind] for p in panes.values()) for panes, _, _ in states] for kind in ("request", "px", "layer", "off_top")}
    empty = [any(p["no_picture"] for p in panes.values()) for panes, _, _ in states]
    # A covered terminal (the 16th value of its row): the screen has the pane's last picture in its place.
    covered_columns = any(p["covered"] is not None for panes, _, _ in states for p in panes.values())
    covered = [any(p["covered"] for p in panes.values()) for panes, _, _ in states]
    busy = [float(s["busy"]) if isinstance(s.get("busy"), (int, float)) else None for s in samples]
    busy_columns, in_acts = any(value is not None for value in busy), set()
    # `commit waits` (the 17th value of a row of 17): each terminal's count of the layout changes that waited one tick
    # more than their first for its frame. An app whose rows have 16 values has no such wait.
    waits = [{pane: p["waits"] for pane, p in panes.items() if p["waits"] is not None} for panes, _, _ in states]
    wait_columns = any(waits)
    no_wait = NOT_IN_THIS_APP if covered_columns else NOT_MEASURED
    # `ahead of grid` (the 18th and 19th values of a row of 19): each terminal's presents of a size whose own grid
    # still waited, and the longest time to the next grid that went. Both cumulative.
    ahead = [{pane: p["ahead"] for pane, p in panes.items() if p["ahead"] is not None} for panes, _, _ in states]
    ahead_columns = any(ahead)
    # The host's samples of the take (the script's clock), or None for a take that has no record of the host.
    host = take.get("host")
    beside = [sample for sample in host.get("samples") or [] if isinstance(sample, dict) and isinstance(sample.get("t_s"), (int, float))] \
        if isinstance(host, dict) else None
    shows = [sum(1 for p in panes.values() if p["shows"]) for panes, _, _ in states]
    t0 = float(trace.get("t0_s") or 0)
    acts = [dict(act) for act in take.get("acts") or [] if not act.get("ignored") and act.get("kind") not in NOT_PANE_ACTS]
    keys = [(act["sent_s"] - t0) * 1000 for act in acts]
    window_cap = float(take.get("act_window_ms") or 1000)
    first_key = next((i for i, t in enumerate(times) if keys and t > keys[0] - interval), len(times))
    rest, program = max(first_key - 1, 0), take.get("program_pane")
    pause_columns = any(p["pause_counters"] is not None for panes, _, _ in states for p in panes.values())
    claimed, rows, merged = set(), [], []

    def blank(index):
        before, now = ink(rest, program), ink(index, program)
        if not before or not now or before[0] / before[1] < 0.005:
            return None
        return now[0] / now[1] < 0.25 * before[0] / before[1]

    for index, (act, key) in enumerate(zip(acts, keys)):
        row = {k: act.get(k) for k in ("label", "chord", "by", "change", "reply_ms", "stroke_ms", "app_said") if act.get(k) is not None}
        row["at_ms"] = round(key, 1)
        start = next((i for i, t in enumerate(times) if t > key - interval), None)
        end_ms = min(keys[index + 1] if index + 1 < len(keys) else times[-1], key + window_cap, times[-1])
        end = next((i for i, t in enumerate(times) if t > end_ms - interval), len(times))
        if not start or start >= end:
            if start and act.get("change") and index + 1 < len(keys) and times[-1] > keys[index + 1]:
                # The trace has no tick between this key and the next (the main thread stalled, or 2 keys in one frame).
                row["error"] = (f"the trace has no display frame between this key and the next one ({round(keys[index + 1] - key, 1)} ms after it): "
                                "its change is in that key's window")
                merged.append(f"{row.get('label')}: {row['error']}")
            else:
                row["error"] = "the key is not in the trace's time (the trace ended, or the clocks differ)"
                failures.append(f"{row.get('label')}: {row['error']}")
            rows.append(row)
            continue
        before = states[start - 1]
        row["panes"] = f"{shows[start - 1]} -> {shows[end - 1]}"
        row["terminals_judged"] = max(sum(1 for p in states[i][0].values() if p["terminal"]) for i in range(start - 1, end))
        change = next((i for i in range(start, end) if states[i][1] != before[1]), None)
        row["frames"] = end - start
        if change is None:
            in_acts.update(range(start, end))  # no frames at rest: the key was sent
            row["error"] = f"the pane rects did not change in the {row['frames']} frames after the key"
            # A split or a close whose window the next key cut short (2 keys that the app ran together): its change is
            # in that key's window. The row has no numbers; the take fails only if the trace's pane count is wrong.
            if act.get("change") and row["frames"] * interval < 0.6 * window_cap and index + 1 < len(keys):
                row["error"] += f" (the next key came {round(keys[index + 1] - key, 1)} ms after it: its change is in that key's window)"
                merged.append(f"{row.get('label')}: {row['error']}")
            else:
                failures.append(f"{row.get('label')}: {row['error']}")
            rows.append(row)
            continue
        # A key that comes while the motion of the key before it still runs can show with the next one: the row says
        # so, and only a wrong count over all the acts of the trace fails the take (below).
        if act.get("change") is not None and shows[end - 1] - shows[start - 1] != act["change"]:
            row["pane_count_in_its_window"] = f"{row['panes']}, not {act['change']:+d}: the change showed in the window of another key"
        run = change + 1 if not mismatch[change] and change + 1 < end and mismatch[change + 1] else change
        lag = 0
        while run + lag < end and mismatch[run + lag]:
            lag += 1
        dirty = [i for i in range(change, end) if mismatch[i] or empty[i] or (i > change and states[i][1] != states[i - 1][1])]
        settled = min((dirty[-1] + 1) if dirty else change, len(times) - 1)
        by_pane = collections.Counter(pane for i in range(start, end) for pane, state in states[i][0].items() if state["mismatch"])
        row.update(
            key_to_change_ms=round(times[change] + interval - key, 1),
            lag_frames=lag, lag_ms=round((times[run + lag] - times[run]) if run + lag < len(times) else lag * interval, 1),
            cut_by_next_key=bool(lag and run + lag >= end and index + 1 < len(keys)),
            size_mismatch_frames=sum(mismatch[start:end]), request_frames=sum(kinds["request"][start:end]),
            px_mismatch_frames=sum(kinds["px"][start:end]), layer_mismatch_frames=sum(kinds["layer"][start:end]),
            size_mismatch_ms=round(sum(mismatch[start:end]) * interval, 1),
            mismatched_terminals=len(by_pane), max_frames_one_terminal=max(by_pane.values(), default=0),
            empty_pane_frames=sum(empty[start:end]), empty_pane_ms=round(sum(empty[start:end]) * interval, 1),
            kept_off_top_frames=sum(kinds["off_top"][start:end]),
            key_to_settled_ms=round(times[settled] + interval - key, 1), settled_in_window=settled < end)
        if covered_columns:
            row["covered_frames"] = sum(covered[start:end])
            row["wrong_picture_frames"] = sum(1 for i in range(start, end) if mismatch[i] or covered[i])
        else:
            row["covered_frames"], row["wrong_picture_frames"] = NOT_MEASURED, row["size_mismatch_frames"]
            row["wrong_picture_note"] = COVERED_NOT_MEASURED
        if wait_columns:
            # Each judged terminal of the settled frame, against its count in the last frame before the key that has
            # it. A terminal that the act made (its pane is in no frame before the key) counts from 0.
            ticks = 0
            for pane, count in waits[settled].items():
                earlier = next((waits[i][pane] for i in range(start - 1, -1, -1) if pane in waits[i]), None)
                if earlier is None and any(pane in states[i][0] for i in range(start)):
                    continue  # its pane was there before the key and its terminal's row was not: no count to start from
                ticks += max(0, count - (earlier or 0))
            row["wait_taken"], row["wait_ticks"] = ticks > 0, ticks
        else:
            row["wait_taken"] = row["wait_ticks"] = no_wait
        if ahead_columns:
            # As the wait: each judged terminal of the settled frame against its count before the key.
            presents = 0
            for pane, (count, _) in ahead[settled].items():
                earlier = next((ahead[i][pane][0] for i in range(start - 1, -1, -1) if pane in ahead[i]), None)
                presents += max(0, count - (earlier or 0))
            row["ahead_of_grid_presents"] = presents
            row["ahead_of_grid_longest_ms"] = max((longest for _, longest in ahead[settled].values()), default=0.0)
        else:
            row["ahead_of_grid_presents"] = row["ahead_of_grid_longest_ms"] = NOT_MEASURED
        motion = act.get("motion_ms")
        row["motion_ms"] = motion
        row["key_to_final_ms"] = round(max(row["key_to_settled_ms"], row["key_to_change_ms"] + motion), 1) if motion is not None else row["key_to_settled_ms"]
        row["final_by"] = "the trace's settled frame" if motion is None or row["key_to_final_ms"] == row["key_to_settled_ms"] else "the app's layout span"
        row["dropped_frames"] = sum(max(0, round((times[i + 1] - times[i]) / interval) - 1)
                                    for i in range(start - 1, min(settled, len(times) - 1)) if times[i + 1] - times[i] > 1.5 * interval)
        # The main time of each frame of the same window: the samples from the key's first frame to the settled one.
        in_acts.update(range(start, settled + 1))
        row["main_ms_per_frame"] = frame_spread(busy[start:settled + 1]) if busy_columns else NOT_MEASURED
        if busy_columns:
            row["main_ms_per_frame_values"] = [round(value, 2) for value in busy[start:settled + 1] if value is not None]
        # The motion's end in the trace's time: the change's frame and the app's span, else the settled frame.
        covering = act.get("motion_end_s")
        motion_end_ms = times[change] + motion if motion is not None else (covering - t0) * 1000 if covering else times[settled]
        motion_end = next((i for i, t in enumerate(times) if t >= motion_end_ms), len(times) - 1)
        if ink:
            judged = [blank(i) for i in range(start, end)]
            row["blank_frames"] = sum(1 for verdict in judged if verdict is True)
            row["blank_ms"] = round(row["blank_frames"] * interval, 1)
            row["blank_judged_frames"] = sum(1 for verdict in judged if verdict is not None)
        if act.get("change") == 1:
            # The pane that this split made: the first pane that shows from the key on and is in no frame before it
            # (and is no other split's). Its empty time is from the first frame with its rect.
            new = next((pane for i in range(start, len(times)) for pane, state in states[i][0].items()
                        if state["shows"] and pane not in before[0] and pane not in claimed), None)
            if new is None:
                row["new_pane_empty"] = f"{NOT_MEASURED}: no pane in the trace that the frames before the key do not have"
            else:
                claimed.add(new)
                born = next(i for i in range(start, len(times)) if states[i][0].get(new, {}).get("shows"))
                rows_of_it = [i for i in range(born, len(times)) if states[i][0].get(new, {}).get("terminal")]
                good = next((i for i in rows_of_it if states[i][0][new]["terminal"][4] > 0 and states[i][0][new]["terminal"][5] > 0
                             and not states[i][0][new]["px"]), None)
                row["new_pane"] = new[-8:]
                if not rows_of_it:
                    row["new_pane_empty"] = (f"{NOT_MEASURED}: the trace has no terminal row for the new pane "
                                             "(an app whose trace_start has no `rescan` lists no terminal made after the start)")
                elif good is None:
                    row["new_pane_empty"] = f"no picture of its layer's size in the {len(times) - born} frames to the trace's end"
                else:
                    row["new_pane_empty_frames"], row["new_pane_empty_ms"] = good - born, round(times[good] - times[born], 1)
                if ink:
                    # The pane's rect in the movie has the panes beside it until the motion ends: ink counts from there.
                    since = max(born, motion_end)
                    text = next((i for i in range(since, len(times)) if (ink(i, new) or (0, 1))[0] >= INK_PIXELS), None)
                    if text is not None:
                        row["new_pane_first_ink_frames"], row["new_pane_first_ink_ms"] = text - born, round(times[text] - times[born], 1)
                        row["new_pane_ink_at_motion_end"] = text == since
                        row["new_pane_ink_counted_from"] = ("the end of its layout span" if motion is not None else
                                                            "the end of the layout span of the key before it (the app ran the 2 as one motion)"
                                                            if covering else "the trace's settled frame (no layout span)")
        if pause_columns:
            pauses = []
            for pane in sorted({pane for i in range(start, end) for pane, state in states[i][0].items() if state["paused"]}):
                first = next(i for i in range(start, end) if states[i][0].get(pane, {}).get("paused"))
                last = first
                while last + 1 < len(times) and states[last + 1][0].get(pane, {}).get("paused"):
                    last += 1
                ended_ms = times[min(last + 1, len(times) - 1)]
                found = {"pane": pane[-8:], "frames": last - first + 1, "ms": round(ended_ms - times[first], 1),
                         "from_change_ms": round(times[first] - times[change], 1), "still_paused_at_the_trace_end": last + 1 >= len(times)}
                if motion is not None:
                    found["end_after_motion_end_ms"] = round(ended_ms - motion_end_ms, 1)
                    found["ended_within_one_frame_of_the_motion_end"] = abs(ended_ms - motion_end_ms) <= interval * 1.01
                pauses.append(found)
            row["pauses"] = pauses
            row["paused_terminals"], row["paused_frames_max"] = len(pauses), max((p["frames"] for p in pauses), default=0)
            row["pause_ms_max"] = max((p["ms"] for p in pauses), default=0)
            row["pauses_not_ended_with_the_motion"] = sum(1 for p in pauses if p.get("ended_within_one_frame_of_the_motion_end") is False)
        if take.get("stalls") is not None:
            lo, hi = t0 + key / 1000, t0 + (min(end_ms, max(times[settled] + interval, key))) / 1000
            near = [stall for stall in take["stalls"] if stall["start_s"] < hi and stall["start_s"] + stall["duration_ms"] / 1000 > lo]
            row["main_stalls"], row["main_stall_max_ms"] = len(near), round(max((stall["duration_ms"] for stall in near), default=0), 1)
            row["main_stall_frames"] = sum(int(stall["duration_ms"] // interval) for stall in near)
        if beside is not None:
            # A build process in a sample of the host from the key to the settled frame, or in the nearest one before the key.
            row["build_beside"] = build_beside(beside, t0 + key / 1000, t0 + (times[settled] + interval) / 1000)
        rows.append(row)
    if acts and not failures and all(act.get("change") is not None for act in acts):
        first, asked = max(next((i for i, t in enumerate(times) if t > keys[0] - interval), 1) - 1, 0), sum(act["change"] for act in acts)
        if shows[-1] - shows[first] != asked:
            failures += merged + [f"the trace's pane count went {shows[first]} -> {shows[-1]} over its {len(acts)} acts, not {asked:+d}"]
    counts = [sum(1 for p in panes.values() if p["terminal"]) for panes, _, _ in states]
    stats = {"frames": len(samples), "median_frame_ms": round(interval, 3), "refresh_ms": trace.get("refresh_ms"), "scale": scale,
             "trace_ms": round(times[-1] - times[0], 1),
             # The frames before the first key: a mismatch there says that the rule does not hold at rest on this app.
             "rest_frames": first_key, "rest_size_mismatch_frames": sum(mismatch[:first_key]), "rest_empty_pane_frames": sum(empty[:first_key]),
             "terminal_rows_with_no_pane": sum(loose for _, _, loose in states),
             "terminals_at_start": counts[0], "terminals_in_the_trace": max(counts),
             # True: a terminal that was made after the trace's start is in it (the app's `rescan`).
             "terminals_grew": max(counts) > counts[0], "pause_columns": pause_columns,
             # True: the terminal rows have `covered` (16 or 17 values). A covered frame before the first key is not at rest.
             "covered_columns": covered_columns, "rest_covered_frames": sum(covered[:first_key]) if covered_columns else NOT_MEASURED,
             # True: the terminal rows have `commit waits` (17 values). True: the samples have `busy`.
             "wait_columns": wait_columns, "busy_columns": busy_columns,
             # True: the terminal rows have `ahead of grid` (19 values).
             "ahead_columns": ahead_columns}
    # The main time of each frame that is in no act's window (before the first key, after each settled frame).
    at_rest = [round(value, 2) for at, value in enumerate(busy) if value is not None and at not in in_acts]
    stats["main_ms_per_frame_rest"] = frame_spread(at_rest) if busy_columns else NOT_MEASURED
    if busy_columns:
        stats["main_ms_per_frame_rest_values"] = at_rest
    if pause_columns:
        # Each counter's change over the trace, summed over the terminals (one made in the trace starts at 0).
        first_seen, last_seen = {}, {}
        for at, (panes, _, _) in enumerate(states):
            for pane, state in panes.items():
                if state["pause_counters"] is not None:
                    first_seen.setdefault(pane, state["pause_counters"] if at == 0 else [0, 0, 0, 0])
                    last_seen[pane] = state["pause_counters"]
        stats["pause_counters"] = {name: sum(last_seen[pane][at] - first_seen[pane][at] for pane in last_seen) for at, name in enumerate(PAUSE_COUNTERS)}
        stats["paused_frames"] = sum(1 for panes, _, _ in states if any(p["paused"] for p in panes.values()))
    return {"acts": rows, "stats": stats, "failures": failures}


def totals_of(rows, rest=()):
    """The totals of the rows of the acts (of one run, or of each run together). `rest`: the main-thread ms of each
    frame at rest of the same runs (`main_ms_per_frame_rest_values` of their traces)."""
    good = [row for row in rows if "error" not in row and "frames" in row]
    finals = sorted(row["key_to_final_ms"] for row in good)
    splits = [row for row in good if row.get("change") == 1]
    paused = [pause for row in good for pause in row.get("pauses") or []]
    covered = [row.get("covered_frames") for row in good]
    out = {"acts": len(rows), "acts_measured": len(good),
           **{key: sum(row[key] for row in good) for key in ("frames", "size_mismatch_frames", "request_frames", "px_mismatch_frames",
                                                              "layer_mismatch_frames", "empty_pane_frames", "dropped_frames")},
           "kept_off_top_frames": (sum(row["kept_off_top_frames"] for row in good) if all("kept_off_top_frames" in row for row in good)
                                   else NOT_MEASURED),
           "max_lag_frames": max((row["lag_frames"] for row in good), default=None), "max_lag_ms": max((row["lag_ms"] for row in good), default=None),
           "lag_frames_p50": statistics.median(row["lag_frames"] for row in good) if good else None,
           "key_to_change_ms_p50": statistics.median(row["key_to_change_ms"] for row in good) if good else None,
           "key_to_final_ms_p50": finals[(len(finals) - 1) // 2] if finals else None, "key_to_final_ms_max": finals[-1] if finals else None,
           "blank_frames": sum(row["blank_frames"] for row in good) if good and all("blank_frames" in row for row in good) else NOT_MEASURED,
           # Covered: measured when each act's rows have the value. A row of before it has its size mismatches alone.
           "covered_frames": sum(covered) if good and all(isinstance(value, int) for value in covered) else NOT_MEASURED,
           "wrong_picture_frames": sum(row.get("wrong_picture_frames", row["size_mismatch_frames"]) for row in good),
           # The acts that took a wait (`commit waits` went up), of the acts of each type: `wait_taken_acts` of `acts`.
           "wait_taken": waits_of(good),
           # The frames of a new size that showed before their PTY had the grid, and the longest such time.
           "ahead_of_grid": ahead_of(good),
           # The main time of each frame, of the acts' windows (key to settled frame) and at rest, each run together.
           "main_ms_per_frame": frame_spread(value for row in good for value in row.get("main_ms_per_frame_values") or []),
           "main_ms_per_frame_rest": frame_spread(rest or [])}
    if good and out["covered_frames"] == NOT_MEASURED:
        out["wrong_picture_note"] = COVERED_NOT_MEASURED
    if splits:
        # Each split's new pane: to its terminal's first picture of its layer's size (the trace), to its first ink (the movie).
        out["new_pane_empty"] = {"splits": len(splits), "frames": spread([row.get("new_pane_empty_frames") for row in splits], 0),
                                 "ms": spread([row.get("new_pane_empty_ms") for row in splits]),
                                 "first_ink_frames": spread([row.get("new_pane_first_ink_frames") for row in splits], 0),
                                 "first_ink_ms": spread([row.get("new_pane_first_ink_ms") for row in splits]),
                                 "not_measured": sum(1 for row in splits if "new_pane_empty_frames" not in row)}
    if any("pauses" in row for row in good):
        out["pauses"] = {"pauses": len(paused), "frames": spread([p["frames"] for p in paused], 0), "ms": spread([p["ms"] for p in paused]),
                         "ended_within_one_frame_of_the_motion_end": sum(1 for p in paused if p.get("ended_within_one_frame_of_the_motion_end") is True),
                         "not_ended_with_the_motion": sum(1 for p in paused if p.get("ended_within_one_frame_of_the_motion_end") is False)}
    if any("main_stalls" in row for row in good):
        out["main_thread"] = {"stalls": sum(row.get("main_stalls") or 0 for row in good),
                              "max_stall_ms": max((row.get("main_stall_max_ms") or 0 for row in good), default=0),
                              "stall_frames": sum(row.get("main_stall_frames") or 0 for row in good)}
    return out


def read_movie(ffmpeg, movie, recorder):
    """The movie as (its frames as gray bytes, the display time of each, width, height), or (None, why not)."""
    try:
        with open(movie + ".frames.json") as f:
            listed = json.load(f)
    except (OSError, ValueError) as error:
        return None, f"{NOT_MEASURED}: the movie's frame file was not read ({error})"
    listed = listed.get("frames") if isinstance(listed, dict) else listed
    shown = [float(row[0]) for row in listed or [] if isinstance(row, list) and len(row) >= 3 and row[2]]
    width, height = int(recorder.get("width") or 0), int(recorder.get("height") or 0)
    if not shown or not width or not height:
        return None, f"{NOT_MEASURED}: the movie has no frame, or the recorder gave no size"
    size, frames = width * height, []
    for mode in (["-fps_mode", "passthrough"], ["-vsync", "0"]):
        try:
            done = subprocess.run([ffmpeg, "-v", "error", "-i", movie, *mode, "-pix_fmt", "gray", "-f", "rawvideo", "-"],
                                  capture_output=True, timeout=300, check=False)
        except (OSError, subprocess.SubprocessError) as error:
            return None, f"{NOT_MEASURED}: ffmpeg did not read the movie ({error})"
        if done.returncode == 0 and done.stdout:
            frames = [done.stdout[at:at + size] for at in range(0, len(done.stdout) - size + 1, size)]
            break
    if not frames or abs(len(frames) - len(shown)) > 2:
        return None, f"{NOT_MEASURED}: ffmpeg gave {len(frames)} frames of {width}x{height} and the frame file has {len(shown)}"
    count = min(len(frames), len(shown))
    return (frames[:count], shown[:count], width, height), f"measured: {count} movie frames"


def ground_of(frame, width, box):
    """The most common gray of a box of a frame (each 4th row): the ground."""
    seen = collections.Counter()
    for y in range(box[1], box[3], 4):
        seen.update(frame[y * width + box[0]:y * width + box[2]])
    return seen.most_common(1)[0][0]


MASKS = {}


def mask_of(value):
    """The table that makes a gray row a row of 0 (ground, 24 grays each way) and 1 (ink)."""
    return MASKS.setdefault(value, bytes(0 if abs(v - value) <= 24 else 1 for v in range(256)))


def movie_at(movie, at):
    """The index of the newest frame of the movie at the host time `at`, or None."""
    shown = movie[1]
    return next((n for n in range(len(shown) - 1, -1, -1) if shown[n] <= at), None)


def ink_reader(movie, trace, take):
    """The movie's ink as a function for `analyze`: (frame index of the trace, pane id) -> (the pixels of the pane's
    wanted terminal rect that are not ground, the rect's pixels), or None; with what it read. (None, why not) when it
    cannot. A display frame's movie frame is the newest one at its tick's time plus 2 intervals (the frame's own time,
    and one more for the window server)."""
    frames, shown, width, height = movie
    samples, ticks, interval, scale, full = trace_frames(trace, take)
    if not samples or not interval:
        return None, f"{NOT_MEASURED}: the trace has no frame"
    t0 = float(trace.get("t0_s") or 0)
    times, states = [t0 + t / 1000 for t in ticks], [state[0] for state in full]

    def region(index, pane):
        """The device-pixel rect that `pane` wants its terminal at in display frame `index` (cut by the pane's shown
        rect and by the movie, 3 pixels in from each edge), or None."""
        state = states[index].get(pane)
        if not state or not state["shows"]:
            return None
        x, y, w, h = state["want"]
        sx, sy, sw, sh = state["shown"]
        left, top, right, bottom = max(x, sx), max(y, sy), min(x + w, sx + sw), min(y + h, sy + sh)
        box = (int(left * scale) + 3, int(top * scale) + 3, min(width, int(right * scale)) - 3, min(height, int(bottom * scale)) - 3)
        return box if box[2] - box[0] > 8 and box[3] - box[1] > 8 else None

    def movie_frame(index):
        found = movie_at(movie, times[index] + 2 * interval / 1000)
        return frames[found] if found is not None else None

    first = next(((i, pane) for i in range(len(states)) for pane in ([take.get("program_pane")] + sorted(states[i]))
                  if pane and region(i, pane) and movie_frame(i) is not None), None)
    if first is None:
        return None, f"{NOT_MEASURED}: no movie frame shows a pane of the trace"
    value, cache = ground_of(movie_frame(first[0]), width, region(*first)), {}
    table = mask_of(value)

    def ink(index, pane):
        frame, box = movie_frame(index), region(index, pane)
        if frame is None or box is None:
            return None
        key = (id(frame), box)
        if key not in cache:
            cache[key] = (sum(frame[y * width + box[0]:y * width + box[2]].translate(table).count(1) for y in range(box[1], box[3])),
                          (box[2] - box[0]) * (box[3] - box[1]))
        return cache[key]
    return ink, f"measured: {len(frames)} movie frames, ground gray {value}"


def rest_rect(trace, take, pane):
    """(the device-pixel rect that `pane` wants its terminal at in the trace's first frame, the scale), or None."""
    samples, _, _, scale, states = trace_frames(trace, take)
    state = states[0][0].get(pane) if states else None
    if not state:
        return None
    x, y, w, h = state["want"]
    return (int(x * scale), int(y * scale), int((x + w) * scale), int((y + h) * scale)), scale


def typing_report(movie, take, rows, rect, scale, interval_ms):
    """The typed keys of `zoom-type`: for each, the key to the first frame of the movie in which the last ink of the
    prompt's row (the cursor) is a cell to the right of where the newest frame before the key has it
    (`key_to_glyph_ms`: the movie's own display times; `cells_first_changed_ms` is the first frame in which those
    cells are not as before at all, which a motion can do with no glyph),
    the app's typing probe row of the key when the app wrote one (`probe_contents_ms`: the key's event to the first
    frame with its echo on the layer), and where the motion of the zoom or unzoom before the key ended.

    The cells: the first text row of the terminal (26 points from its top: the prompt's row after `clear`), from 16
    points left of the row's last ink in the frame before the key to 48 points right of it. That place does not move
    in a zoom of the top pane of 2 (its top-left corner stays). Each frame is read as ink against its own ground, so a
    dim over the pane does not count; 16 pixels that are not as before are a glyph (a cursor that moves a cell is more)."""
    frames, shown, width, height = movie
    left, top, right, _ = rect
    box = (left + 3, top + 2, min(right, width) - 3, min(top + 2 + int(26 * scale), height))
    probes = take.get("typing_probe_rows") or []
    layout = {row.get("label"): row for row in rows}
    keys = []

    def mask(n, x0, x1):
        table = mask_of(ground_of(frames[n], width, box))
        return [frames[n][y * width + x0:y * width + x1].translate(table) for y in range(box[1], box[3])]

    for act in take.get("acts") or []:
        if act.get("kind") != "type":
            continue
        key = act["sent_s"]
        row = {k: act.get(k) for k in ("label", "where", "chord", "by", "reply_ms", "app_said", "after_key_ms")}
        near = [probe for probe in probes if abs(float(probe.get("event_uptime_ns") or 0) / 1e9 - key) < 0.0005]
        if near:
            # `complete` 0 and no `contents_ms`: the app's probe saw the key and no frame with its echo.
            row["probe_complete"] = near[0].get("complete")
        if near and near[0].get("contents_ms") not in (None, ""):
            row["probe_contents_ms"] = round(float(near[0]["contents_ms"]), 1)
        reference = movie_at(movie, key)
        if reference is None:
            row["error"] = "the movie has no frame before the key"
        else:
            def last_ink(n, x0, x1):
                return max(line.rfind(b"\x01") for line in mask(n, x0, x1))
            end = box[0] + max(last_ink(reference, box[0], box[2]), 0)
            x0, x1 = max(box[0], end - int(16 * scale)), min(box[2], end + int(48 * scale))
            was, was_end, step = mask(reference, x0, x1), last_ink(reference, x0, x1), max(3, int(4 * scale))
            later = [n for n in range(reference + 1, len(frames)) if shown[n] <= key + 2.0]
            changed = next((n for n in later if sum(1 for a, b in zip(b"".join(was), b"".join(mask(n, x0, x1))) if a != b) >= 16), None)
            # The glyph: the row's last ink (the cursor, after the text) is 4 points or more to the right of where it
            # was, in a frame and in the frame after it. A motion that dims or fades the picture does not do that.
            glyph = next((n for n in later if last_ink(n, x0, x1) >= was_end + step
                          and (n + 1 >= len(frames) or last_ink(n + 1, x0, x1) >= was_end + step)), None)
            if changed is not None:
                row["cells_first_changed_ms"] = round((shown[changed] - key) * 1000, 1)
            if glyph is None:
                row["error"] = "no frame of the movie in the 2 s after the key has the row's last ink a cell to the right"
            else:
                row["key_to_glyph_ms"] = round((shown[glyph] - key) * 1000, 1)
                row["key_to_glyph_frames"] = round(row["key_to_glyph_ms"] / interval_ms, 1)
            if act.get("after_key_ms") is not None:
                # Did the motion itself change those cells before the typed key (from the zoom key to it)? Then the
                # motion moves the picture there, and this key's glyph time can be the motion's, not the key's.
                still = movie_at(movie, key - act["after_key_ms"] / 1000)
                if still is not None and still < reference:
                    held = mask(still, x0, x1)
                    row["cells_changed_before_the_key"] = any(
                        sum(1 for a, b in zip(b"".join(held), b"".join(mask(n, x0, x1))) if a != b) >= 16 for n in range(still + 1, reference + 1))
        act_before = layout.get(act.get("after"))
        if act_before and "key_to_change_ms" in act_before:
            ended = act_before["key_to_change_ms"] + (act_before["motion_ms"] if act_before.get("motion_ms") is not None
                                                      else act_before["key_to_settled_ms"] - act_before["key_to_change_ms"])
            row["motion_end_after_type_key_ms"] = round(ended - (act.get("after_key_ms") or 0), 1)
            row["motion_end_by"] = "the app's layout span" if act_before.get("motion_ms") is not None else "the trace's settled frame"
            if "key_to_glyph_ms" in row:
                row["glyph_after_motion_end_ms"] = round(row["key_to_glyph_ms"] - row["motion_end_after_type_key_ms"], 1)
        keys.append(row)
    places = sorted({row["where"] for row in keys})
    return {"keys": keys,
            "by_place": {place: {"key_to_glyph_ms": spread([row.get("key_to_glyph_ms") for row in keys if row["where"] == place]),
                                 "probe_contents_ms": spread([row.get("probe_contents_ms") for row in keys if row["where"] == place]),
                                 "glyph_after_motion_end_ms": spread([row.get("glyph_after_motion_end_ms") for row in keys if row["where"] == place]),
                                 "no_glyph": sum(1 for row in keys if row["where"] == place and "error" in row)} for place in places},
            "probe": f"{len(probes)} rows of the app's typing probe" if probes else f"{NOT_MEASURED}: the app wrote no typing probe row "
                     "(launched by this script with CMUX_NEXT_TYPING_PROBE only for --scenario zoom-type without --stress)"}


def longest_gap(changes, lo, hi):
    """The longest time with no change in [lo, hi], from the times of the changes (the last one before `lo` and the
    first one after `hi` bound it, else `lo` and `hi` do)."""
    points = ([max((t for t in changes if t < lo), default=lo)] + [t for t in changes if lo <= t <= hi]
              + [min((t for t in changes if t > hi), default=hi)])
    return max(b - a for a, b in zip(points, points[1:]))


def stream_report(movie, trace, take, rows, rect, pane):
    """The stream's visible delay of `zoom-stream`: the longest time with no new picture of the stream, for each act
    (its key to its final frame) and at rest (the trace's start to the first key). By the movie: 2 frames differ when
    2 rows or more of the middle rows of the stream terminal's rect (as it is before the zoom) are not the same ink.
    The patch is the left third of the rect (each line of the stream starts with its number: the rest of a line is
    the same text in each line). A motion that moves or scales the picture also changes those rows, so by the movie a
    pause can look shorter than it is. By the trace: the frames in which the terminal's Ghostty frame counter went up (`trace_gap_ms`)."""
    t0 = float(trace.get("t0_s") or 0)
    samples, ticks, interval, _, states = trace_frames(trace, take)
    counted = [(t0 + ticks[i] / 1000, states[i][0][pane]["terminal"][6]) for i in range(len(ticks))
               if states[i][0].get(pane, {}).get("terminal")]
    drawn = [t for (t, count), (_, last) in zip(counted[1:], counted) if count != last]
    seen = []
    if movie:
        frames, shown, width, height = movie
        left, top, right, bottom = rect
        box = (left + 3, top + (bottom - top) // 4, min(width, left + (right - left) // 3), min(height, bottom - (bottom - top) // 4))
        table = mask_of(ground_of(frames[0], width, box))
        lines = [[frame[y * width + box[0]:y * width + box[2]].translate(table) for y in range(box[1], box[3])] for frame in frames]
        seen = [shown[n] for n in range(1, len(frames)) if sum(1 for a, b in zip(lines[n], lines[n - 1]) if a != b) >= 2]
    first_key = min((act["sent_s"] for act in take.get("acts") or [] if not act.get("ignored")), default=None)
    by_label = {act.get("label"): act for act in take.get("acts") or [] if not act.get("ignored")}

    def gaps(lo, hi):
        return {"movie_gap_ms": round(longest_gap(seen, lo, hi) * 1000, 1) if seen else NOT_MEASURED,
                "trace_gap_ms": round(longest_gap(drawn, lo, hi) * 1000, 1) if drawn else NOT_MEASURED, "window_ms": round((hi - lo) * 1000, 1)}

    out = {"acts": [], "rest": gaps(t0 + 0.05, first_key) if first_key and first_key > t0 + 0.1 else None,
           "movie_changes": len(seen), "trace_draws": len(drawn)}
    for row in rows:
        act = by_label.get(row.get("label"))
        if act and "key_to_final_ms" in row:
            out["acts"].append({"label": row["label"], **gaps(act["sent_s"], act["sent_s"] + row["key_to_final_ms"] / 1000)})
    for key in ("movie_gap_ms", "trace_gap_ms"):
        out[key] = spread([act[key] for act in out["acts"]])
    return out


# ---------------------------------------------------------------------------------------------------------------------
# The app: the films script's helpers (its key steps, its reads of what is over the window, its session helper).

def films():
    spec = importlib.util.spec_from_file_location("pane_motion_films_for_terminal_resize_atomic", os.path.join(HERE, "pane-motion-films.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def clock():
    """This script's clock, in seconds: the Mac's uptime without its sleep, the clock of a trace's `t0_s`
    (CACurrentMediaTime). `time.monotonic()` is that clock from Python 3.10 on; an older one (the system's 3.9.6)
    counts from its own first read, and then no key was in its trace's time (2026-12-08: each act of a take said
    `the key is not in the trace's time`). A system without that clock: `time.monotonic()`."""
    raw = getattr(time, "CLOCK_UPTIME_RAW", None)
    return time.clock_gettime(raw) if raw is not None else time.monotonic()


def wait_until(at):
    """Returns at the time `at` of the script's clock, within a millisecond. A sleep alone is not that: on the Mac
    mini of 2026-12-07 a sleep of 60 ms in this script (started by ssh, no window) returned up to 150 ms late (the
    system's timer coalescing), and the keys of a burst went 90 to 330 ms apart for an asked 200. So the last 300 ms
    of a wait are a loop on the clock (one core, for the time of a burst)."""
    while True:
        left = at - clock()
        if left <= 0:
            return
        if left > 0.45:
            time.sleep(left - 0.3)  # sleep-ok: the part of the wait that a late return cannot spoil


_ORIG_SUBPROCESS_RUN = subprocess.run
_ORIG_OS_WALK = os.walk
_USE_LINUX_PROC = sys.platform.startswith("linux")


def _ps_is_system():
    return shutil.which("ps") in ("/bin/ps", "/usr/bin/ps")


def process_names():
    """The name of each process that runs, by `ps -Aco comm=` (one call, no shell, no root). A test replaces this."""
    if _USE_LINUX_PROC and subprocess.run is _ORIG_SUBPROCESS_RUN and _ps_is_system():
        names = []
        try:
            with os.scandir("/proc") as it:
                for entry in it:
                    ename = entry.name
                    if not ename.isdigit():
                        continue
                    try:
                        fd = os.open(f"/proc/{ename}/comm", os.O_RDONLY)
                    except OSError:
                        continue
                    try:
                        raw = os.read(fd, 256)
                    except OSError:
                        continue
                    finally:
                        os.close(fd)
                    comm = raw.rstrip(b"\r\n").decode("utf-8", "replace")
                    if comm:
                        names.append(comm)
            return names
        except OSError:
            pass
    done = subprocess.run(["ps", "-Aco", "comm="], capture_output=True, text=True, timeout=10, check=False)
    return done.stdout.splitlines()


def host_load():
    """The load averages of 1, 5 and 15 minutes, or None."""
    try:
        return [round(value, 2) for value in os.getloadavg()]
    except OSError:
        return None


def host_clock(word):
    """The wall clock (epoch seconds and a UTC string) and the script's clock, as `<word>_at`, `<word>_at_utc`, `<word>_s`."""
    now = time.time()
    return {f"{word}_at": round(now, 3), f"{word}_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)), f"{word}_s": clock()}


def host_sample():
    """One sample of the host: the script's clock, the 1-minute load, and how many processes of each of BUILD_NAMES
    run (the names that have one). `error` in place of `builds` when the processes were not listed."""
    sample = {"t_s": round(clock(), 3), "load": (host_load() or [None])[0]}
    try:
        seen = collections.Counter(name.strip() for name in process_names())
        sample["builds"] = {name: seen[name] for name in BUILD_NAMES if seen[name]}
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        sample["error"] = str(error)[:200]
    return sample


class HostWatch:
    """The host while a take runs: one sample at `start`, then one each `every` seconds on a daemon thread, until
    `stop` (which the take calls when it ends and when it fails)."""

    def __init__(self, every):
        self.every, self.samples, self.done = max(0.05, float(every)), [], threading.Event()
        self.thread = threading.Thread(target=self.watch, daemon=True)

    def start(self):
        self.samples.append(host_sample())  # just before the first key, on the take's own thread
        self.thread.start()
        return self

    def watch(self):
        while not self.done.wait(self.every):
            self.samples.append(host_sample())

    def stop(self):
        self.done.set()
        if self.thread.is_alive():
            self.thread.join(15)
        return list(self.samples)


class Take:
    """One run of one scenario in a workspace of its own."""

    def __init__(self, rpc, films_module, opts, scenario, name, scratch):
        self.rpc, self.films, self.opts, self.scenario, self.name, self.scratch = rpc, films_module, opts, scenario, name, scratch
        self.stress = films_module.STRESS
        self.st = self.stress.Stress(rpc, log=lambda line: None)
        self.acts, self.segments, self.workspace, self.serial, self.watch = [], [], None, 0, None
        self.trace_mode = "rescan asked; this scenario makes no terminal in its trace, so the app's answer to it was not seen"

    def panes(self):
        found = self.st.workspace(self.workspace)
        if not isinstance(found, dict):
            raise RunFailed("the layout read gave no workspace")
        return len(self.st.panes(found)), sum(1 for screen in found.get("screens") or [] if screen.get("zoomed_pane"))

    def start_program(self, pane, program):
        """The set-up of one terminal: about 12 lines, then the program (or the prompt). Waits for the file that the
        last command makes."""
        tab = next((t.get("id") for t in self.st.settled_tabs(self.workspace, pane) if t.get("kind") == "terminal"), None)
        if not tab:
            raise RunFailed(f"the pane {pane} has no terminal tab")
        self.serial += 1
        ready = os.path.join(self.scratch, f"ready-{os.getpid()}-{self.name}-{self.serial}")
        long = "terminal-resize-atomic " * 14
        lines = "ls -la /usr/lib | head -8; pwd; " + (f"echo {long}" if self.opts.wrapped_lines <= 1 else f"yes '{long.strip()}' | head -{self.opts.wrapped_lines} | cat -n")
        if program == "shell":
            text = f"{lines}; touch '{ready}'\r"
        elif program in REAL_PROGRAMS:
            page = os.path.join(self.scratch, "terminal_resize_atomic_page.txt")
            with open(page, "w") as f:
                f.writelines(f"{number:4d} {long.strip()}\n" for number in range(1, 201))
            text = f"{lines}; touch '{ready}'; {REAL_PROGRAMS[program]} '{page}'\r"
        else:
            fixture = os.path.join(self.scratch, "terminal_resize_atomic_fixture.py")
            with open(fixture, "w") as f:
                f.write(FIXTURE)
            text = f"{lines}; '{sys.executable}' '{fixture}' {program} {self.opts.repaint_ms:g} '{ready}'\r"
        self.st.send(tab, text)
        if not self.stress.wait(lambda: os.path.exists(ready), 30, step=0.05):
            raise RunFailed(f"the terminal of the pane {pane} did not run the set-up line in 30 s (program {program})")
        if program in REAL_PROGRAMS:
            time.sleep(1.0)  # sleep-ok: the editor or pager starts after the ready file and paints its first screen
        return tab

    def typing_preflight(self, tab):
        """zoom-type: does `debug.key` type into this terminal? The shell gets a function `tra` (by the terminal's
        own send), then `t`, `r`, `a` and Return go by `debug.key`: the function makes a file when the shell read
        those 4 keys. Then the screen is cleared, so the prompt is the terminal's first row."""
        mark = os.path.join(self.scratch, f"typed-{os.getpid()}-{self.name}")
        self.st.send(tab, f"tra() {{ touch '{mark}'; }}\r")
        time.sleep(0.5)  # sleep-ok: the shell reads the function's line before the keys
        said = []
        for key in ("t", "r", "a", "return"):
            reply = self.rpc("debug.key", {"key": key, "modifiers": []})
            said.append(f"{key}: {reply.get('handled_by')}: {reply.get('action')} {reply.get('error') or ''}".strip() if isinstance(reply, dict) else f"{key}: {reply}")
        if not self.stress.wait(lambda: os.path.exists(mark), 5, step=0.05):
            raise RunFailed(f"debug.key does not type into the terminal: the shell did not run the 4 keys `tra` Return in 5 s; the app said {said}; "
                            "no other hook of this app types one key into a terminal at a time that the script has "
                            "(bench-typing.py types by debug.key too), so zoom-type has no number here")
        self.st.send(tab, "clear\r")
        time.sleep(0.8)  # sleep-ok: the cleared screen and its prompt are drawn before the take

    def type_key(self, label, where, after=None):
        """zoom-type: one printable key-down by `debug.key`, with the script's clock as the event's time (the app's
        typing probe, when it is on, writes that time in its row: `event_uptime_ns`)."""
        sent = clock()
        reply = self.rpc("debug.key", {"key": TYPED_KEY, "modifiers": [], "timestamp": sent})
        reply = reply if isinstance(reply, dict) else {"error": f"debug.key: {reply}"}
        act = {"kind": "type", "label": label, "where": where, "chord": TYPED_KEY, "by": "debug.key", "sent_s": sent,
               "reply_ms": round((clock() - sent) * 1000, 1), "app_said": f"{reply.get('handled_by')}: {reply.get('action')}"}
        if after:
            act["after"], act["after_key_ms"] = after[0], round((sent - after[1]) * 1000, 1)
        self.acts.append(act)
        if reply.get("error"):
            raise RunFailed(f"the app refused the typed key ({label}): {str(reply['error'])[:300]}")
        return act

    def key(self, chord, label, change, on_send=None):
        """One key-down by `debug.key` (the films script's `one-key` form), timed by this script's clock."""
        sent = clock()
        if on_send:
            on_send(sent)
        said = self.films.send_keys(self.rpc, "one-key", chord, "shell")
        act = {"label": label, "chord": chord, "by": "debug.key", "change": change, "sent_s": sent,
               "reply_ms": round((clock() - sent) * 1000, 1), "app_said": "; ".join(said.get("handled_by") or [])}
        self.acts.append(act)
        if said.get("error"):
            act["error"] = str(said["error"])[:300]
            raise RunFailed(f"the app refused the key {chord} ({label}): {act['error']}; handled_by {said.get('handled_by')}; trace {said.get('trace')}")
        return act

    def burst(self, chord, label, count, change):
        start, gap = clock(), self.opts.gap_ms / 1000
        for index in range(count):
            wait_until(start + index * gap)  # the asked time from key to key
            self.key(chord, f"{label} {index + 1}", change)
        time.sleep(self.opts.settle_ms / 1000)  # sleep-ok: the settle after the last key of a burst, in the trace

    def expect(self, what, read, want):
        seen = self.stress.wait(lambda: (lambda value: [value] if value == want else None)(read()), 5, step=0.1)
        if not seen:
            said = [act.get("app_said") for act in self.acts[-8:]]
            raise RunFailed(f"{what}: {read()}, not {want}; the app's words for the last keys: {said}; {self.over()}")

    def over(self):
        """What is over the window, in words, for a failure."""
        try:
            dialogs, overlays, messages, refusals = self.films.over_window(self.rpc)
        except Exception as error:  # noqa: BLE001  a read that failed must not hide the failure that it is for
            return f"what is over the window was not read: {error}"
        return (f"dialogs: {[self.films.dialog_words(d) for d in dialogs]}; overlays: {overlays}; messages: {messages}; "
                f"the app's last refusals: {refusals[-3:]}")

    def trace_start(self):
        """A new trace: the app's samplers list the terminals that exist at this call, and no terminal made after it.
        So the closes of `column` get a trace of their own, which has each terminal that the splits made."""
        index = len(self.segments)
        path = os.path.join(self.opts.out, self.name + (".trace.json" if not index else f".trace{index + 1}.json"))
        if os.path.exists(path):
            os.remove(path)
        asked = clock()
        # `rescan`: the app finds its samplers' views again at each tick, so a terminal made after this call is in
        # the trace. An app without it ignores the word (see `rescan_seen`).
        reply = self.rpc("debug.motion", {"action": "trace_start", "at": "commit", "rescan": True,
                                          "targets": ["panes", "terminal", "dividers", "late", "window"]})
        if not isinstance(reply, dict) or not reply.get("running"):
            raise RunFailed(f"trace_start: {reply}")
        self.segments.append({"trace_file": os.path.basename(path), "trace_start_s": [asked, clock()], "first_act": len(self.acts), "open": True})
        time.sleep(LEAD_S)  # sleep-ok: the still lead of the trace before its first key

    def trace_stop(self):
        segment = self.segments[-1] if self.segments else None
        if not segment or not segment.pop("open", False):
            return
        path = os.path.join(self.opts.out, segment["trace_file"])
        stopped = self.rpc("debug.motion", {"action": "trace_stop", "path": path})
        segment["acts_end"] = len(self.acts)
        segment["trace_stop"] = {k: stopped.get(k) for k in ("samples", "refresh_ms", "t0_s")} if isinstance(stopped, dict) else str(stopped)[:200]
        if not self.stress.wait(lambda: os.path.exists(path), 20, step=0.05):
            segment["error"] = f"the app did not write the trace to {path} in 20 s"

    def rescan_seen(self):
        """After the splits: does the running trace have more terminal rows in its last frame than in its first? Then
        the app's `rescan` works and the one trace has each terminal. Read from the trace itself (`trace_read` with a
        path: the app writes what it has so far, and the trace goes on)."""
        path = os.path.join(self.scratch, f"rescan-{os.getpid()}-{self.name}.json")
        try:
            self.rpc("debug.motion", {"action": "trace_read", "path": path})
        except Exception:  # noqa: BLE001  a read that failed is the two-trace way, not a failed take
            pass

        def rows():
            try:
                with open(path) as f:
                    samples = [s for s in json.load(f).get("samples") or [] if isinstance(s, dict)]
            except (OSError, ValueError):
                return None
            return [len(s.get("terminal") or []) for s in samples] or None
        counts = self.stress.wait(rows, 20, step=0.1)
        if counts and counts[-1] > counts[0]:
            self.trace_mode = f"rescan: one trace has the splits and the closes (terminal rows {counts[0]} -> {counts[-1]} over the splits)"
            return True
        self.trace_mode = ("two traces: " + (f"the terminal rows did not grow over the splits ({counts[0]} -> {counts[-1]}), so this app's trace_start "
                                             "has no `rescan`" if counts else "the trace was not read after the splits")
                           + "; the splits' trace judges the first terminal only, and a second trace has the closes")
        return False

    def column(self, first):
        before = self.panes()[0]
        # --split-verb splitRight: Cmd-D, a pane beside the others, so a split and a close change the terminals' widths.
        self.burst(SIDE_SPLIT_CHORD if self.opts.split_verb == "splitRight" else SPLIT_CHORD, "split", self.opts.splits, 1)
        self.expect(f"the pane count after {self.opts.splits} splits (it was {before})", lambda: self.panes()[0], before + self.opts.splits)
        focused = (self.st.window_showing(self.workspace) or {}).get("focused_pane")
        if focused == first:
            raise RunFailed("the pane with the focus after the splits is the first pane: a close would take the program's terminal, so none was sent")
        if not self.rescan_seen():
            self.trace_stop()
            self.trace_start()
        closes = before + self.opts.splits - 1
        self.burst(CLOSE_CHORD, "close", closes, -1)
        self.expect(f"the pane count after {closes} closes", lambda: self.panes()[0], 1)

    def zoom(self, first, repeats=1, typed=False):
        """Zoom and unzoom, `repeats` times. `typed` (zoom-type): one printable key at rest before each zoom, and one
        TYPE_AFTER_S after each zoom key and each unzoom key."""
        for index in range(repeats):
            tail = f" {index + 1}" if repeats > 1 else ""
            if typed:
                self.type_key(f"type at rest{tail}", "rest")
                time.sleep(0.5)  # sleep-ok: the key at rest is on the display before the zoom key
            for label, want in (("zoom", 1), ("unzoom", 0)):
                if typed:
                    # The typed key goes TYPE_AFTER_S after the zoom key's send, on a call of its own: the app answers
                    # the zoom key's call only after it ran the key (70 to 200 ms on the app of 2026-12-07).
                    held = {}

                    def later(name=label, word=label + tail, held=held):
                        try:
                            held["sent"].wait(10)
                            wait_until(held["at"] + TYPE_AFTER_S)  # the asked time from the zoom key to the typed key
                            self.type_key(f"type in {word}", name, after=(word, held["at"]))
                        except BaseException as error:  # noqa: BLE001  given to the take's own thread below
                            held["error"] = error
                    held["sent"] = threading.Event()
                    typist = threading.Thread(target=later, daemon=True)
                    typist.start()
                    act = self.key(self.films.ZOOM_CHORD, label + tail, 0, on_send=lambda sent, held=held: (held.update(at=sent), held["sent"].set()))
                    typist.join(30)
                    if held.get("error"):
                        raise held["error"]
                else:
                    act = self.key(self.films.ZOOM_CHORD, label + tail, 0)
                time.sleep(self.opts.settle_ms / 1000)  # sleep-ok: the settle after the key, in the trace
                if self.panes()[1] != want:
                    if typed:
                        raise RunFailed(f"the {label} key changed nothing (zoomed panes {self.panes()[1]}, not {want}); {self.over()}")
                    # The key changed nothing: the same motion by the action, as the films script does.
                    act["ignored"] = f"the key changed nothing (zoomed panes {self.panes()[1]}, not {want})"
                    sent = clock()
                    reply = self.st.action(self.films.ZOOM_ACTION, target=f"pane:{first}")
                    again = {"label": label + tail, "chord": self.films.ZOOM_CHORD, "by": f"action.run {self.films.ZOOM_ACTION}", "change": 0, "sent_s": sent,
                             "reply_ms": round((clock() - sent) * 1000, 1)}
                    self.acts.append(again)
                    if isinstance(reply, dict) and reply.get("error"):
                        raise RunFailed(f"the app refused the action {self.films.ZOOM_ACTION}: {reply['error']}")
                    time.sleep(self.opts.settle_ms / 1000)  # sleep-ok: the settle after the action, in the trace
                    self.expect(f"the zoomed panes after the {label} by the key and by the action", lambda: self.panes()[1], want)

    def divider_drag(self):
        """--repeats times: the first divider out DRAG_PX to the right and, a settle later, back. One `debug.mouse`
        request for each step, sent at the films script's rate from the stroke's first step; the button goes down
        before the first stroke and up with the last step. Each stroke is one act."""
        rate, found = self.films.DRAG_RATE, self.rpc("debug.mouse", {"action": "move", "divider": "first"})
        if not isinstance(found, dict) or "x" not in found:
            raise RunFailed(f"debug.mouse found no divider: {str(found)[:300]}")
        home, steps = (found["x"], found["y"]), max(2, int(rate * DRAG_STROKE_S))
        far, last = (home[0] + DRAG_PX, home[1]), home
        self.rpc("debug.mouse", {"action": "drag", "x": home[0], "y": home[1], "to_x": home[0], "to_y": home[1], "steps": 1, "release": False})
        strokes = [stroke for index in range(self.opts.repeats) for stroke in ((f"drag out {index + 1}", home, far), (f"drag back {index + 1}", far, home))]
        for index, (label, start, goal) in enumerate(strokes):
            sent = clock()
            act = {"label": label, "chord": "divider", "by": "debug.mouse", "change": 0, "sent_s": sent, "steps": steps, "rate_asked": rate}
            self.acts.append(act)
            for step in range(1, steps + 1):
                wait_until(sent + (step - 1) / rate)  # the pointer's pace, not a wait for a result
                point = (start[0] + (goal[0] - start[0]) * step / steps, start[1])
                reply = self.rpc("debug.mouse", {"action": "drag", "x": last[0], "y": last[1], "to_x": point[0], "to_y": point[1], "steps": 1,
                                                 "press": False, "release": index == len(strokes) - 1 and step == steps})
                last = point
                if isinstance(reply, dict) and reply.get("error"):
                    raise RunFailed(f"the app refused a step of the drag ({label}, step {step}): {str(reply['error'])[:300]}")
            act["stroke_ms"] = round((clock() - sent) * 1000, 1)
            time.sleep(self.opts.settle_ms / 1000)  # sleep-ok: the settle after the stroke, in the trace

    def window_resize(self):
        """--repeats times: the window's bottom-right corner DRAG_PX to the left and, a settle later, back. The button
        goes down on the corner, one `debug.mouse` request for each step at the films script's rate, and up: AppKit's
        own live resize reads the events. The corner moves sideways only, so the panes keep their top-left place in
        the window. Each stroke is one act with `window_width`, before and after. AppKit begins the resize at the
        first move, so the window goes a few points less than the pointer (2026-12-08: 157 of 160); a stroke after
        which the window went the other way, or less than 3/4 of DRAG_PX, fails. The window gets its first frame
        back when the strokes end elsewhere (a take that failed between two strokes left it narrower for the next)."""
        def frame():
            found = self.rpc("debug.window_frame", {})
            got = found.get("frame") if isinstance(found, dict) else None
            if not (isinstance(got, list) and len(got) == 4):
                raise RunFailed(f"debug.window_frame gave no frame: {str(found)[:300]}")
            return [float(value) for value in got]
        rate = self.films.DRAG_RATE
        steps = max(2, int(rate * DRAG_STROKE_S))
        strokes = [stroke for index in range(self.opts.repeats) for stroke in ((f"window narrower {index + 1}", -DRAG_PX), (f"window wider {index + 1}", DRAG_PX))]
        first = frame()
        try:
            for label, change in strokes:
                wide, high = frame()[2:]
                corner = (wide - 1, high - 1)
                self.rpc("debug.mouse", {"action": "down", "x": corner[0], "y": corner[1]})
                sent = clock()
                act = {"label": label, "chord": "window corner", "by": "debug.mouse", "change": 0, "sent_s": sent, "steps": steps, "rate_asked": rate}
                self.acts.append(act)
                try:
                    for step in range(1, steps + 1):
                        wait_until(sent + (step - 1) / rate)  # the pointer's pace, not a wait for a result
                        x = corner[0] + change * step / steps
                        reply = self.rpc("debug.mouse", {"action": "drag", "x": x, "y": corner[1], "to_x": x, "to_y": corner[1], "steps": 1, "press": False, "release": False})
                        if isinstance(reply, dict) and reply.get("error"):
                            raise RunFailed(f"the app refused a step of the corner's drag ({label}, step {step}): {str(reply['error'])[:300]}")
                finally:
                    self.rpc("debug.mouse", {"action": "up", "x": corner[0] + change, "y": corner[1]})  # the button never stays down
                act["stroke_ms"] = round((clock() - sent) * 1000, 1)
                time.sleep(self.opts.settle_ms / 1000)  # sleep-ok: the settle after the stroke, in the trace
                act["window_width"] = [wide, frame()[2]]
                went = act["window_width"][1] - wide
                if went * change <= 0 or abs(went) < abs(change) * 0.75:
                    raise RunFailed(f"the window did not follow its corner ({label}): its width went {wide:g} -> {act['window_width'][1]:g}, asked {change:+d}")
        finally:
            if any(abs(now - was) > 0.5 for now, was in zip(frame(), first)):
                self.rpc("debug.window_frame", {"frame": first})

    def create_split(self):
        """The maker key --creates times, --create-gap-ms from key-down to key-down, then the split key one gap after
        the last. Each create goes on a call of its own at its time: the app answers a key's call only after it ran
        the key, so the creates before it are still unanswered when the next one goes. Returns `creates` of the take."""
        count, gap, before = self.opts.creates, self.opts.create_gap_ms / 1000, self.panes()[0]
        names = CREATE_CHORD.split("+")
        start, made, at = clock() + 0.05, [], len(self.acts)

        def create(index):
            wait_until(start + index * gap)
            act = {"kind": "create", "label": f"create {index + 1}", "chord": CREATE_CHORD, "by": "debug.key", "sent_s": clock()}
            made.append(act)
            try:
                reply = self.rpc("debug.key", {"key": names[-1], "modifiers": names[:-1]})
            except Exception as error:  # noqa: BLE001  given to the take's own thread below, as the app's refusal is
                reply = {"error": repr(error)}
            reply = reply if isinstance(reply, dict) else {"error": f"debug.key: {reply}"}
            error = reply.get("error") or (reply.get("refused_action") and f"the app did not run {reply['refused_action']}")
            act.update(answered_s=clock(), app_said=f"{reply.get('handled_by')}: {reply.get('action')}", **({"error": str(error)[:300]} if error else {}))
        threads = [threading.Thread(target=create, args=(index,), daemon=True) for index in range(count)]
        for thread in threads:
            thread.start()
        wait_until(start + count * gap)
        split = self.key(SPLIT_CHORD, "split after creates", 1)
        for thread in threads:
            thread.join(30)
        made.sort(key=lambda act: act["sent_s"])
        self.acts[at:at] = made
        late = [act["label"] for act in made if act.get("answered_s", float("inf")) > split["sent_s"]]
        for act in made:
            act["reply_ms"] = round((act.pop("answered_s") - act["sent_s"]) * 1000, 1) if "answered_s" in act else None
        refused = [f"{act['label']}: {act['error']}" for act in made if act.get("error")]
        if refused:
            raise RunFailed(f"the app refused {len(refused)} of the {count} creates: {refused[:3]}")
        time.sleep(self.opts.settle_ms / 1000)  # sleep-ok: the settle after the split, in the trace
        self.expect(f"the pane count after the creates and the split (it was {before})", lambda: self.panes()[0], before + 1)
        return {"asked": count, "gap_ms": self.opts.create_gap_ms, "chord": CREATE_CHORD, "said": sorted({act.get("app_said") for act in made}),
                "unanswered_at_the_split": len(late), "unanswered": late, "reply_ms": spread([act.get("reply_ms") for act in made]),
                "split_after_last_create_ms": round((split["sent_s"] - made[-1]["sent_s"]) * 1000, 1) if made else None}

    def host_end(self, take):
        """Stops the host's watch, once, and gives the take what it saw: the samples, the wall clock and the load."""
        watch, self.watch = self.watch, None
        if watch:
            take["host"].update(samples=watch.stop(), **host_clock("ended"), load_after=host_load())

    def hangs(self):
        """The app's main-thread watchdog (`debug.hangs`): its counters and its newest records, or None without it."""
        try:
            reply = self.rpc("debug.hangs", {"limit": 128})
        except Exception:  # noqa: BLE001  an app without the watchdog's read: the report says NOT MEASURED
            return None
        return reply if isinstance(reply, dict) and "installed" in reply else None

    def run(self, program):
        """Returns the take (acts, spans, recorder, files) after the acts. RunFailed with the app's words when an
        act did not happen; the workspace is closed in each case."""
        rpc, st, opts, out = self.rpc, self.st, self.opts, self.opts.out
        take = {"scenario": self.scenario, "program": program, "repaint_ms": opts.repaint_ms, "gap_ms": opts.gap_ms, "name": self.name,
                "act_window_ms": opts.act_window_ms, "tolerance_px": opts.tolerance_px, "split_verb": opts.split_verb, "wrapped_lines": opts.wrapped_lines,
                "reduce_motion_asked": bool(getattr(opts, "reduce_motion", False))}
        self.workspace = st.new_workspace()
        if not self.workspace:
            raise RunFailed(f"no new workspace: {st.refusals[-1:]}")
        recording = spans = False
        try:
            st.show(self.workspace)
            first = self.stress.wait(lambda: (st.panes(st.workspace(self.workspace)) or [{}])[0].get("id"), 30, step=0.05)
            if not first:
                raise RunFailed("the new workspace has no pane")
            take["program_pane"] = first
            tab = self.start_program(first, program)
            if self.scenario not in ("column", "create-split"):
                verb = opts.split_verb or ("splitRight" if self.scenario in RESIZE_SCENARIOS else "splitDown")
                second = st.split(self.workspace, first, verb)
                if not second:
                    raise RunFailed(f"{verb} made no second pane: {st.refusals[-1:]}")
                self.start_program(second, program if self.scenario == "zoom" else "shell")
            st.focus_pane(first)
            if self.scenario == "zoom-type":
                self.typing_preflight(tab)
            time.sleep(1.0)  # sleep-ok: the prompt, or the program's first picture, is drawn and still before the take
            dialogs, overlays, _, refusals = self.films.over_window(rpc)
            if dialogs or overlays:
                raise RunFailed(f"before the take: {self.over()}")
            take["panes_before"] = self.panes()[0]
            movie = os.path.join(out, self.name + ".mov")
            for path in (movie, movie + ".frames.json", movie + ".scan"):
                if os.path.exists(path):
                    os.remove(path)
            take["movie"] = None if opts.no_movie else os.path.basename(movie)
            if not opts.no_movie:
                started = rpc("debug.motion", {"action": "record_start", "path": movie, "seconds": 60, "mbps": opts.mbps})
                if not isinstance(started, dict) or started.get("error"):
                    raise RunFailed(f"record_start: {started}")
                recording = True
                state = self.stress.wait(lambda: (lambda r: r if isinstance(r, dict) and (r.get("capturing") or r.get("error")) else None)(
                    rpc("debug.motion", {"action": "record_read"})), 10, step=0.1) or {}
                if not state.get("capturing"):
                    raise RunFailed(f"the recorder did not start to capture: {state.get('error') or 'no word in 10 s'}")
                take["recorder"] = {k: started.get(k) for k in ("width", "height", "scale", "filter", "source_rect")}
                take["scale"] = started.get("scale")
            before_hangs = self.hangs()
            # The host from just before the first key to the last settle: its load, and the builds that run beside the take.
            take["host"] = {"sample_s": opts.host_sample_s, **host_clock("started"), "load_before": host_load()}
            self.watch = HostWatch(opts.host_sample_s).start()
            asked = clock()
            rpc("debug.motion", {"action": "start"})
            spans, take["motion_start_s"] = True, [asked, clock()]
            self.trace_start()
            if self.scenario == "column":
                self.column(first)
            elif self.scenario == "key-resize":
                self.burst(GROW_CHORD, "grow", opts.repeats, 0)
                self.burst(SHRINK_CHORD, "shrink", opts.repeats, 0)
            elif self.scenario == "divider-drag":
                self.divider_drag()
            elif self.scenario == "window-resize":
                self.window_resize()
            elif self.scenario == "create-split":
                take["creates"] = self.create_split()
            else:
                self.zoom(first, repeats=1 if self.scenario == "zoom" else opts.repeats, typed=self.scenario == "zoom-type")
            time.sleep(TAIL_S)  # sleep-ok: the still tail of the trace after the last settle
            self.trace_stop()
            self.host_end(take)
            after_hangs = self.hangs()
            if before_hangs and after_hangs:
                # The watchdog's records that began in the take (their clock, CLOCK_UPTIME_RAW, is the script's).
                take["stalls"] = [{"start_s": float(r.get("start_uptime_ns") or 0) / 1e9, "duration_ms": float(r.get("duration_ms") or 0),
                                   "task_owner": r.get("task_owner"), "verdict": r.get("verdict")}
                                  for r in after_hangs.get("records") or [] if float(r.get("start_uptime_ns") or 0) / 1e9 >= asked]
                take["hangs"] = {"threshold_ms": after_hangs.get("threshold_ms"), "installed": after_hangs.get("installed"),
                                 **{key: (after_hangs.get(key) or 0) - (before_hangs.get(key) or 0) for key in ("count", "long_frames")},
                                 "max_ms_since_the_launch": after_hangs.get("max_ms"), "max_gap_ms_since_the_launch": after_hangs.get("max_gap_ms"),
                                 "records_read": len(after_hangs.get("records") or [])}
            probe = getattr(opts, "typing_probe", None)
            if probe and os.path.exists(probe):
                with open(probe, newline="") as f:
                    take["typing_probe_rows"] = [{k: row.get(k) for k in ("index", "complete", "contents_ms", "commit_ms", "event_uptime_ns")}
                                                 for row in csv.DictReader(f)][-400:]
            take["panes_after"] = self.panes()[0]
            _, _, _, after = self.films.over_window(rpc)
            new = self.films.new_refusals(refusals, after)
            if new:
                raise RunFailed(f"the app refused in the take: {new}")
        finally:
            take["acts"], take["segments"], take["trace_mode"] = self.acts, self.segments, self.trace_mode
            self.host_end(take)  # a take that failed: the watch's thread stops with it
            try:
                self.trace_stop()
                if spans:
                    said = rpc("debug.motion", {"action": "stop"})
                    take["spans"] = [{k: span.get(k) for k in ("name", "ms", "at_ms")} for span in (said.get("spans") or [])
                                     if isinstance(span, dict) and span.get("name") == "layout"][:200] if isinstance(said, dict) else []
                    take["motion"] = {k: said.get(k) for k in ("speed", "reduce_motion", "animations_enabled", "pane_animations",
                                                                "disabled_categories")} if isinstance(said, dict) else None
                if recording:
                    rpc("debug.motion", {"action": "record_stop"})
                    read = self.stress.wait(lambda: (lambda r: r if isinstance(r, dict) and (r.get("written") or r.get("error")) else None)(
                        rpc("debug.motion", {"action": "record_read"})), 60, step=0.25) or {"error": "the movie was not written in 60 s"}
                    take.setdefault("recorder", {}).update({k: read.get(k) for k in ("frames", "first_t", "last_t", "complete", "stopped_by",
                                                                                     "movie_status", "write_error", "error") if read.get(k) is not None})
            finally:
                # A dialog that the take left gets the app's Cancel, then the workspace of the take is closed.
                try:
                    for dialog in self.films.over_window(rpc)[0]:
                        rpc("debug.dialog", {"id": dialog.get("id"), "dismiss": True})
                except Exception:  # noqa: BLE001  the close below still runs
                    pass
                st.action("closeWorkspace", {"confirm": True}, target=f"workspace:{self.workspace}", focus=False)
                st.close()
                scan = os.path.join(out, self.name + ".mov.scan")
                if os.path.exists(scan):
                    os.remove(scan)  # the recorder's kept rows and columns: megabytes that this script does not read
        return take


def measure(take, out, ffmpeg):
    """The report of one take from its files in `out`."""
    movie, blank_said = None, f"{NOT_MEASURED}: no movie"
    path = take.get("movie") and os.path.join(out, take["movie"])
    if path and os.path.exists(path):
        if not ffmpeg:
            blank_said = f"{NOT_MEASURED}: no ffmpeg on this host; the movie is {take['movie']}"
        else:
            movie, blank_said = read_movie(ffmpeg, path, take.get("recorder") or {})
    # The app's `layout` span of each act, by its time: the first span that starts from 20 ms before the act's key to
    # the next key. `at_ms` is from the app's `start`, which the script's clock has within the call's time.
    acts, begun = take.get("acts") or [], (take.get("motion_start_s") or [None])[0]
    live = [act for act in acts if not act.get("ignored") and act.get("kind") not in NOT_PANE_ACTS]
    for index, act in enumerate(live):
        until = live[index + 1]["sent_s"] if index + 1 < len(live) else act["sent_s"] + 1.0
        act["motion_ms"] = next((span.get("ms") for span in take.get("spans") or []
                                 if begun is not None and act["sent_s"] - 0.02 <= begun + (span.get("at_ms") or 0) / 1000 < until), None)
        # An act with no span of its own (the app ran it in the motion of the key before it): where that span ends.
        ends = [begun + ((span.get("at_ms") or 0) + (span.get("ms") or 0)) / 1000 for span in take.get("spans") or []
                if begun is not None and begun + (span.get("at_ms") or 0) / 1000 < act["sent_s"] - 0.02] if act["motion_ms"] is None else []
        act["motion_end_s"] = max(ends) if ends and max(ends) > act["sent_s"] else None
    rows, failures, stats, clocks, first_trace = [], [], [], [], None
    for segment in take.get("segments") or []:
        if segment.get("error"):
            failures.append(segment["error"])
            continue
        with open(os.path.join(out, segment["trace_file"])) as f:
            trace = json.load(f)
        first_trace = first_trace or trace
        part = {**take, "acts": acts[segment["first_act"]:segment.get("acts_end", len(acts))]}
        ink = None
        if movie:
            try:
                ink, said = ink_reader(movie, trace, part)
                blank_said = said if ink is None or blank_said.startswith("measured") else blank_said
            except Exception as error:  # noqa: BLE001  the movie's check must not cost the trace's numbers
                ink, blank_said = None, f"{NOT_MEASURED}: the movie's check failed ({error!r})"
        found = analyze(trace, part, ink)
        rows += found["acts"]
        failures += found["failures"]
        stats.append({"trace_file": segment["trace_file"], **found["stats"]})
        clock = round((float(trace.get("t0_s") or 0) - segment["trace_start_s"][0]) * 1000, 1)
        clocks.append(clock)
        if not -50 <= clock <= 2000:
            failures.append(f"the trace's clock is not the script's: the first tick of {segment['trace_file']} is {clock} ms from its trace_start call")
    motion = take.get("motion") or {}
    # --reduce-motion asked for an app that animates no pane motion: each frame is judged all the same.
    if not take.get("reduce_motion_asked") and (motion.get("reduce_motion") is True or motion.get("animations_enabled") is False
                                                or motion.get("pane_animations") is False or "panes" in (motion.get("disabled_categories") or [])):
        failures.append(f"the app animates no pane motion: {motion}")
    report = {key: take.get(key) for key in ("scenario", "program", "repaint_ms", "gap_ms", "name", "movie", "panes_before", "panes_after",
                                             "motion", "recorder", "reduce_motion_asked", "creates")}
    grew = any(stat.get("terminals_grew") for stat in stats)
    at_rest = [value for stat in stats for value in stat.get("main_ms_per_frame_rest_values") or []]
    report.update(
        acts=rows, totals=totals_of(rows, at_rest), traces=stats, failures=failures, blank_check=blank_said,
        # The 16th value of the terminal rows, and the samples' `busy` (the frames at rest of each trace of the run).
        covered_check=("measured: the terminal rows have `covered` (16 or 17 values)" if any(stat.get("covered_columns") for stat in stats) else
                       f"{NOT_MEASURED}: this app's terminal rows have no `covered` value (it is the 16th value of a row of 16 or 17)"),
        wait_check=("measured: the terminal rows have `commit waits` (17 values)" if any(stat.get("wait_columns") for stat in stats) else
                    f"{NOT_IN_THIS_APP}: this app's terminal rows have 16 values, and it has no wait for a terminal's frame"
                    if any(stat.get("covered_columns") for stat in stats) else
                    f"{NOT_MEASURED}: this app's terminal rows have no `commit waits` value (it is the 17th value of a row of 17)"),
        main_ms_per_frame_rest=frame_spread(at_rest),
        clock={"first_tick_after_trace_start_ms": clocks,
               "says": "each trace's first tick on the script's clock, from its trace_start call: a few frames when the 2 clocks are one"},
        # What the take saw of the app's `rescan` (a take of before the word: by the trace count alone).
        trace_mode=take.get("trace_mode") or ("rescan (a terminal made after the trace's start is in it)" if grew else
                                              f"{len(stats)} trace(s), no terminal made after a trace's start is in one"),
        empty_pane="a pane of the trace whose terminal shows no picture (IOSurface 0). For the pane that a split made see `new_pane_empty` "
                   "in its row and in `totals`: measured when the trace has that pane's terminal (the app's `rescan`), else NOT MEASURED",
        ignored_acts=[{k: act.get(k) for k in ("label", "by", "ignored")} for act in acts if act.get("ignored")])
    # The pauses of the terminals' output (an app with TerminalOutputPause: terminal rows of 20 values).
    if any(stat.get("pause_columns") for stat in stats):
        counters = {name: sum((stat.get("pause_counters") or {}).get(name, 0) for stat in stats) for name in PAUSE_COUNTERS}
        report["pauses"] = {"counters": counters, "paused_frames": sum(stat.get("paused_frames") or 0 for stat in stats),
                            "ended_at_limit": counters["ended_at_limit"],
                            "flag": f"{counters['ended_at_limit']} pause(s) ended at the limit, not with the motion" if counters["ended_at_limit"] else None}
    else:
        report["pauses"] = (f"{NOT_MEASURED}: this app's terminal rows have no pause values (only rows of 20 values have them; "
                            "an app whose rows have 16 or 17 values has no pause)")
    # The main thread: the watchdog's stalls (each of its threshold or more), and the ticks that the trace missed.
    if take.get("stalls") is not None:
        hangs = take.get("hangs") or {}
        report["main_thread"] = {
            "source": f"debug.hangs: each time the main thread did not answer for {hangs.get('threshold_ms')} ms or more "
                      "(a shorter stall is in no record: see `main_ms_per_frame`, the samples' `busy`), and the trace's missed ticks (`dropped_frames`)",
            **hangs, "stalls_in_the_take": len(take["stalls"]), "max_stall_ms": round(max((s["duration_ms"] for s in take["stalls"]), default=0), 1),
            "stalls": take["stalls"][:40]}
    else:
        report["main_thread"] = (f"{NOT_MEASURED}: no `debug.hangs` record of this take (an app without the watchdog, or a take of before "
                                 "this was read); there is `main_ms_per_frame` (the samples' `busy`, when the trace has it) and "
                                 "`dropped_frames` (the ticks that the trace missed)")
    # The host beside the take: a build process in a sample makes the run's timings void. It does not fail the run.
    report["host"] = host_report(take.get("host"), rows)
    if isinstance(report["host"], dict):
        seen = report["host"]["build_samples"]
        report["void_for_timings"] = seen > 0 if isinstance(seen, int) else None
    interval = stats[0].get("median_frame_ms") if stats else None
    spot = rest_rect(first_trace, take, take.get("program_pane")) if first_trace else None
    if take.get("scenario") == "zoom-type":
        if movie and spot and interval:
            report["typing"] = typing_report(movie, take, rows, spot[0], spot[1], interval)
            if not any("key_to_glyph_ms" in key for key in report["typing"]["keys"]):
                failures.append("zoom-type: no typed key's glyph was found in the movie")
        else:
            report["typing"] = f"{NOT_MEASURED}: zoom-type reads the glyph from the movie ({blank_said})"
            failures.append("zoom-type: no movie to read the typed keys from")
    if take.get("scenario") == "zoom-stream" and first_trace and spot:
        report["stream"] = stream_report(movie, first_trace, take, rows, spot[0], take.get("program_pane"))
    return report


def summary(report, run):
    totals, traces = report.get("totals") or {}, report.get("traces") or [{}]
    new, pauses, main = totals.get("new_pane_empty") or {}, report.get("pauses"), report.get("main_thread")
    show = lambda found: f"p50 {found['p50']} max {found['max']}" if found else NOT_MEASURED  # noqa: E731
    busy = lambda found: f"p50 {found['p50']} p95 {found['p95']} max {found['max']}" if isinstance(found, dict) else NOT_MEASURED  # noqa: E731
    said = (f"acts {totals.get('acts_measured')}/{totals.get('acts')}, frames {totals.get('frames')}, size_mismatch_frames {totals.get('size_mismatch_frames')} "
            f"(request {totals.get('request_frames')}, layer {totals.get('layer_mismatch_frames')}, px {totals.get('px_mismatch_frames')}), "
            f"covered_frames {totals.get('covered_frames')}, wrong_picture_frames {totals.get('wrong_picture_frames')}, "
            f"wait taken {waits_words(totals.get('wait_taken'))}, ahead of grid {ahead_words(totals.get('ahead_of_grid'), traces[0].get('median_frame_ms'))}, "
            f"empty_pane_frames {totals.get('empty_pane_frames')}, kept_off_top_frames {totals.get('kept_off_top_frames', NOT_MEASURED)}, "
            f"lag p50 {totals.get('lag_frames_p50')} max {totals.get('max_lag_frames')} frames / {totals.get('max_lag_ms')} ms, "
            f"key_to_final p50 {totals.get('key_to_final_ms_p50')} ms max {totals.get('key_to_final_ms_max')} ms, dropped {totals.get('dropped_frames')}, "
            f"blank_frames {totals.get('blank_frames')}, frame {traces[0].get('median_frame_ms')} ms, "
            f"at rest {sum(t.get('rest_size_mismatch_frames') or 0 for t in traces)} mismatch frames of {sum(t.get('rest_frames') or 0 for t in traces)}")
    if new:
        said += (f", new pane empty frames {show(new.get('frames'))} / ms {show(new.get('ms'))} ({new.get('not_measured')} of {new.get('splits')} splits "
                 f"{NOT_MEASURED}), first ink ms {show(new.get('first_ink_ms'))}")
    if isinstance(pauses, dict):
        found = totals.get("pauses") or {}
        said += (f", pauses {found.get('pauses')} frames {show(found.get('frames'))} ms {show(found.get('ms'))}, not ended with the motion "
                 f"{found.get('not_ended_with_the_motion')}, counters {pauses.get('counters')}")
        said += f", FLAG: {pauses['flag']}" if pauses.get("flag") else ""
    else:
        said += f", pauses {NOT_MEASURED}"
    said += (f", main stalls {main.get('stalls_in_the_take')} max {main.get('max_stall_ms')} ms (of {main.get('threshold_ms')} ms or more)"
             if isinstance(main, dict) else f", main stalls {NOT_MEASURED}")
    said += f", main ms per frame in the acts {busy(totals.get('main_ms_per_frame'))}, at rest {busy(totals.get('main_ms_per_frame_rest'))}"
    host = report.get("host")
    if report.get("void_for_timings"):
        names = ", ".join(f"{name} x{count}" for name, count in host["builds"].items())
        said += f", VOID FOR TIMINGS: a build ran beside it ({names}; max load {host.get('load_max')})"
    elif host_state(report) == "clean":
        said += f", host: no build beside it in {host.get('samples')} samples, max load {host.get('load_max')}"
    else:
        said += f", {HOST_NOT_RECORDED}"
    if isinstance(report.get("creates"), dict):
        said += f", creates {report['creates'].get('asked')}, unanswered at the split {report['creates'].get('unanswered_at_the_split')}"
    typing, stream = report.get("typing"), report.get("stream")
    if isinstance(typing, dict):
        for place, found in typing.get("by_place", {}).items():
            said += (f", key to glyph {place}: {show(found.get('key_to_glyph_ms'))} ms (probe {show(found.get('probe_contents_ms'))} ms"
                     + (f", after the motion's end {show(found.get('glyph_after_motion_end_ms'))} ms" if place != "rest" else "") + f", no glyph {found.get('no_glyph')})")
    if isinstance(stream, dict):
        rest = stream.get("rest") or {}
        said += (f", stream's longest gap in the acts: movie {show(stream.get('movie_gap_ms'))} ms, trace {show(stream.get('trace_gap_ms'))} ms; "
                 f"at rest: movie {rest.get('movie_gap_ms')} ms, trace {rest.get('trace_gap_ms')} ms")
    said += f", trace mode: {str(report.get('trace_mode'))[:110]}"
    failed = f" FAILED: {'; '.join(report['failures'])[:900]}" if report.get("failures") else ""
    return f"TERMINAL-RESIZE-ATOMIC {report.get('scenario')} {report.get('program')} run {run}: {said}{failed}"


def table(report):
    columns = ("label", "by", "panes", "terminals_judged", "key_to_change_ms", "lag_frames", "lag_ms", "size_mismatch_frames", "request_frames",
               "layer_mismatch_frames", "px_mismatch_frames", "covered_frames", "wrong_picture_frames", "wait_taken", "wait_ticks", "ahead_of_grid_presents",
               "ahead_of_grid_longest_ms", "mismatched_terminals",
               "empty_pane_frames", "kept_off_top_frames", "motion_ms", "key_to_settled_ms", "key_to_final_ms", "dropped_frames", "blank_frames", "new_pane_empty_frames", "new_pane_empty_ms",
               "new_pane_first_ink_ms", "paused_terminals", "paused_frames_max", "pause_ms_max", "pauses_not_ended_with_the_motion",
               "main_stall_max_ms", "main_stall_frames", "main_ms_per_frame", "build_beside")
    lines = ["  " + " | ".join(columns)]

    def word(row, column):
        value = row.get(column, row.get("error", "") if column == "panes" else "-")
        return f"p50 {value['p50']} p95 {value['p95']} max {value['max']}" if column == "main_ms_per_frame" and isinstance(value, dict) else str(value)

    for row in report.get("acts") or []:
        lines.append("  " + " | ".join(word(row, c) for c in columns))
    typing = report.get("typing")
    if isinstance(typing, dict):
        columns = ("label", "where", "after_key_ms", "reply_ms", "key_to_glyph_ms", "key_to_glyph_frames", "probe_contents_ms",
                   "probe_complete", "cells_first_changed_ms", "motion_end_after_type_key_ms", "glyph_after_motion_end_ms",
                   "cells_changed_before_the_key", "error")
        lines.append("  " + " | ".join(columns))
        lines += ["  " + " | ".join(str(row.get(c, "-")) for c in columns) for row in typing["keys"]]
    stream = report.get("stream")
    if isinstance(stream, dict):
        lines += [f"  stream {act['label']}: longest gap movie {act['movie_gap_ms']} ms, trace {act['trace_gap_ms']} ms in {act['window_ms']} ms"
                  for act in stream["acts"]] + [f"  stream at rest: {stream.get('rest')}"]
    return "\n".join(lines)


def all_totals(reports):
    """The totals of each run together."""
    out = {"runs": len(reports), "runs_failed": sum(1 for report in reports if report.get("failures")),
           **totals_of([row for report in reports for row in report.get("acts") or []],
                       [value for report in reports for stat in report.get("traces") or [] for value in stat.get("main_ms_per_frame_rest_values") or []])}
    # The runs by their host: those with a build beside them are void for timings (they are in these totals all the same).
    out["host"] = hosts_of(reports)
    out["runs_void_for_timings"] = [report.get("run") for report in reports if host_state(report) == "void"]
    flagged = [report.get("run") for report in reports if isinstance(report.get("pauses"), dict) and report["pauses"].get("flag")]
    if any(isinstance(report.get("pauses"), dict) for report in reports):
        out["pause_counters"] = {name: sum(report["pauses"]["counters"][name] for report in reports if isinstance(report.get("pauses"), dict))
                                 for name in PAUSE_COUNTERS}
        out["runs_with_a_pause_ended_at_the_limit"] = flagged
    keys = [key for report in reports if isinstance(report.get("typing"), dict) for key in report["typing"]["keys"]]
    if keys:
        out["typing"] = {place: {"key_to_glyph_ms": spread([key.get("key_to_glyph_ms") for key in keys if key["where"] == place]),
                                 "probe_contents_ms": spread([key.get("probe_contents_ms") for key in keys if key["where"] == place]),
                                 "glyph_after_motion_end_ms": spread([key.get("glyph_after_motion_end_ms") for key in keys if key["where"] == place])}
                         for place in sorted({key["where"] for key in keys})}
    streams = [act for report in reports if isinstance(report.get("stream"), dict) for act in report["stream"]["acts"]]
    if streams:
        out["stream"] = {"movie_gap_ms": spread([act["movie_gap_ms"] for act in streams]), "trace_gap_ms": spread([act["trace_gap_ms"] for act in streams]),
                         "rest_movie_gap_ms": spread([(report["stream"].get("rest") or {}).get("movie_gap_ms") for report in reports if isinstance(report.get("stream"), dict)]),
                         "rest_trace_gap_ms": spread([(report["stream"].get("rest") or {}).get("trace_gap_ms") for report in reports if isinstance(report.get("stream"), dict)])}
    return out


# ---------------------------------------------------------------------------------------------------------------------
# --compare: the reports of earlier runs as one table for each scenario, a group of columns for each label. No app.

NOT_APPLICABLE = "n/a"  # a column that the row cannot have: a close makes no pane, only an unzoom has a cover
CASE_PROGRAMS = ("shell", "altscreen", "editor", "pager", "eraser", "stream")  # the cases' order
CASE_WORDS = {"shell": "shell", "altscreen": "alt screen", "editor": "editor (vim)", "pager": "pager (less)", "eraser": "eraser", "stream": "stream"}
KINDS = {"column": ("split", "close", None), "zoom": ("zoom", "unzoom", None)}  # the rows of a case; None: acts that say neither
KIND_WORDS = {"split": "splits", "close": "closes", "zoom": "zoom", "unzoom": "unzoom", None: "other acts"}
ZOOMS = ("zoom", "zoom-type", "zoom-stream")  # the scenarios with unzooms
# (the cell's key, the column's heading, the scenarios whose table has it: None for each, what a build beside a run
# does to it: `T` a timing, which is then left out; `C` a count, which is kept and marked; None for neither).
COMPARE_COLUMNS = (
    ("runs", "runs", None, None), ("acts", "acts", None, None), ("frames", "frames", None, None),
    ("size_mismatch_frames", "wrong-size frames", None, "C"), ("size_mismatch_frames_per_act", "wrong-size frames per act mean / max", None, "C"),
    ("covered_frames", "covered frames", None, "C"), ("covered_frames_per_unzoom", "covered frames per unzoom mean / max", ZOOMS, "C"),
    ("wrong_picture_frames", "wrong-picture frames", None, "C"), ("lag_frames", "lag frames p50 / max", None, "T"),
    ("wait_taken", "wait taken (acts)", None, "T"),
    ("blank_frames", "blank frames (of judged)", None, "C"), ("blank_frames_per_act", "blank frames per act mean / max", None, "C"),
    ("dropped_frames", "dropped frames", None, "C"), ("own_turn_ms", "own turn ms p50 / p95 / max", None, "T"),
    ("key_to_change_ms", "key to change ms p50 / max", None, "T"), ("key_to_final_ms", "key to final ms p50 / worst", None, "T"),
    ("main_ms_per_frame", "main ms per frame p50 / p95 / max", None, "T"), ("main_stalls", "main stalls (count, max ms)", None, "T"),
    ("new_pane_empty_ms", "new-pane empty ms p50 / max", ("column",), "T"), ("new_pane_first_ink_ms", "new-pane first ink ms p50 / max", ("column",), "T"),
    ("key_to_glyph_ms_rest", "key to glyph ms at rest p50 / max", ("zoom-type",), "T"),
    ("key_to_glyph_ms_zoom", "key to glyph ms in zoom p50 / max", ("zoom-type",), "T"),
    ("key_to_glyph_ms_unzoom", "key to glyph ms in unzoom p50 / max", ("zoom-type",), "T"),
    ("stream_movie_gap_ms", "longest gap in the acts ms p50 / max (movie)", ("zoom-stream",), "T"),
    ("stream_movie_gap_rest_ms", "longest gap at rest ms p50 / max (movie)", ("zoom-stream",), "T"),
    ("stream_trace_gap_ms", "longest gap in the acts ms p50 / max (trace)", ("zoom-stream",), "T"),
    ("stream_trace_gap_rest_ms", "longest gap at rest ms p50 / max (trace)", ("zoom-stream",), "T"))
TIMINGS = {key for key, _, _, what in COMPARE_COLUMNS if what == "T"}
COUNTS = {key for key, _, _, what in COMPARE_COLUMNS if what == "C"}
SUMMARIES_NOTE = ("pooled from run summaries (a report kept only its own p50 and max of the value): the p50 is the lower middle of the runs' p50, "
                  "the p95 and the max are the largest of theirs; none is a percentile of the pooled values")


def compare_columns(scenario):
    """[(the cell's key, the column's heading)] of a scenario's table, the same for each label."""
    return [(key, heading) for key, heading, only, _ in COMPARE_COLUMNS if only is None or scenario in only]


def hosts_of(runs):
    """The runs of some reports by their host (`host_state`): how many are clean, void and not recorded, the highest
    load that a run saw, and the most of each build process."""
    states, loads, builds = [host_state(run) for run in runs], [], {}
    for run, state in zip(runs, states):
        host = run.get("host") if isinstance(run.get("host"), dict) else {}
        if isinstance(host.get("load_max"), (int, float)):
            loads.append(host["load_max"])
        for name, count in (host.get("builds") or {}).items() if state == "void" else ():
            builds[name] = max(builds.get(name, 0), count)
    return {"runs": len(runs), "clean": states.count("clean"), "void": states.count("void"), "host_not_recorded": states.count("not recorded"),
            "load_max": max(loads) if loads else HOST_NOT_RECORDED, "builds": builds}


def report_files(folder):
    """The reports of this script under `folder` (an --out folder and its subfolders): [(the path from the folder, the
    document)], by path. A report is a JSON object with `runs` and a scenario of this script; the takes, the traces
    and the movies' frame files beside it are not read."""
    valid_scenarios = frozenset(SCENARIOS + MORE_SCENARIOS)
    if os.walk is not _ORIG_OS_WALK:
        found = []
        for root, folders, names in os.walk(folder):
            folders.sort()
            for name in sorted(names):
                if not name.endswith(".json") or name.endswith((".take.json", ".frames.json")) or ".trace" in name:
                    continue
                path = os.path.join(root, name)
                try:
                    with open(path) as f:
                        document = json.load(f)
                except (OSError, ValueError):
                    continue
                if (isinstance(document, dict) and isinstance(document.get("runs"), list) and document.get("scenario") in valid_scenarios
                        and str(document.get("tool") or "terminal-resize-atomic.py").endswith("terminal-resize-atomic.py")):
                    found.append((os.path.relpath(path, folder), document))
        return found
    found = []
    stack = [(str(folder), "")]
    while stack:
        cur_dir, rel_dir = stack.pop()
        subdirs = []
        json_files = []
        try:
            with os.scandir(cur_dir) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            subdirs.append((name, entry.path))
                            continue
                    except OSError:
                        continue
                    if name.endswith(".json") and not name.endswith((".take.json", ".frames.json")) and ".trace" not in name:
                        json_files.append((name, entry.path))
        except OSError:
            continue
        json_files.sort()
        for name, full in json_files:
            try:
                with open(full) as f:
                    document = json.load(f)
            except (OSError, ValueError):
                continue
            if (isinstance(document, dict) and isinstance(document.get("runs"), list) and document.get("scenario") in valid_scenarios
                    and str(document.get("tool") or "terminal-resize-atomic.py").endswith("terminal-resize-atomic.py")):
                rel = f"{rel_dir}/{name}" if rel_dir else name
                found.append((rel, document))
        subdirs.sort(reverse=True)
        for name, full in subdirs:
            sub_rel = f"{rel_dir}/{name}" if rel_dir else name
            stack.append((full, sub_rel))
    return found


def case_of(document):
    """The case of a report: (its place in the table, its words, its facts). The place: the program (shell, alt
    screen, eraser, stream), then the repaint ms (none last), then a stress run after the same case without it."""
    scenario, program, stress, repaint = document.get("scenario"), document.get("program"), bool(document.get("stress")), None
    if scenario in MORE_SCENARIOS and scenario not in PROGRAM_SCENARIOS:
        words, place = scenario, 0
    else:
        if program in ("eraser", "altscreen"):
            said = [document.get("repaint_ms")] + [run.get("repaint_ms") for run in document["runs"] if isinstance(run, dict)]
            repaint = next((value for value in said if isinstance(value, (int, float))), None)
        words = CASE_WORDS.get(program, str(program))
        if repaint is not None and (program == "eraser" or repaint != 40):
            words += f" {repaint:g} ms"
        place = CASE_PROGRAMS.index(program) if program in CASE_PROGRAMS else len(CASE_PROGRAMS)
    return ((place, repaint is None, repaint or 0, stress), words + (" stress" if stress else ""),
            {"program": program, "repaint_ms": repaint, "stress": stress})


def pane_acts(run):
    """The rows of the pane acts of one run of a report (a run that failed has its take's acts: the typed keys and
    the keys that changed nothing are no rows)."""
    return [row for row in run.get("acts") or [] if isinstance(row, dict) and row.get("kind") not in NOT_PANE_ACTS and not row.get("ignored")]


def act_kind(scenario, row):
    """Which row of its case an act is in: `split` or `close` (column), `zoom` or `unzoom` (zoom), None when the act
    says neither (`act_type`); "" in a scenario that has one row for each case."""
    if scenario not in KINDS:
        return ""
    kind = act_type(row)
    return kind if kind in KINDS[scenario] else None


def pooled(parts, digits=1, frames=False):
    """One cell of percentiles from the parts that are pooled, each (its values, its own summary or None): `spread` of
    the values of each part together (`frame_spread` with `frames`), or NOT MEASURED. A part with a summary and no
    value (a report that keeps only its own p50 and max) makes the cell `pooled_from_run_summaries`: see SUMMARIES_NOTE."""
    count = "frames" if frames else "n"
    fold = (lambda values: frame_spread(values, digits)) if frames else (lambda values: spread(values, digits) or NOT_MEASURED)
    parts = [([value for value in values or [] if isinstance(value, (int, float))], summary) for values, summary in parts]
    kept = [summary for values, summary in parts
            if not values and isinstance(summary, dict) and all(isinstance(summary.get(key), (int, float)) for key in ("p50", "max"))]
    if not kept:
        return fold([value for values, _ in parts for value in values])
    each = kept + [fold(values) for values, _ in parts if values]
    middles = sorted(one["p50"] for one in each)
    out = {"p50": middles[(len(middles) - 1) // 2]}
    if frames:
        out["p95"] = max((one["p95"] for one in each if isinstance(one.get("p95"), (int, float))), default=NOT_MEASURED)
    out.update({"max": max(one["max"] for one in each), count: sum(one.get(count) or 0 for one in each), "pooled_from_run_summaries": True})
    return out


def compare_cell(scenario, kind, runs):
    """The cells of one label in one row of a scenario's table: the runs of the case under that label, pooled.
    `kind`: the acts of the row (`act_kind`). A value that the label does not have is NOT MEASURED, never 0."""
    cell = dict.fromkeys([key for key, _ in compare_columns(scenario)], NOT_MEASURED)
    if scenario == "column" and kind == "close":
        cell.update(new_pane_empty_ms=NOT_APPLICABLE, new_pane_first_ink_ms=NOT_APPLICABLE)
    if scenario == "zoom" and kind == "zoom":
        cell["covered_frames_per_unzoom"] = NOT_APPLICABLE
    if not runs:
        return cell
    hosts = hosts_of(runs)
    cell.update(runs=len(runs), runs_failed=sum(1 for run in runs if run.get("failures")), runs_clean=hosts["clean"], runs_void=hosts["void"],
                runs_host_not_recorded=hosts["host_not_recorded"])
    # Each run with its host's state and its acts of this row. The counts are of each run. The timings are of the
    # runs with no build beside them: `good` and `timed` are the measured acts of the one and of the other.
    parts = [(run, host_state(run), [row for row in pane_acts(run) if act_kind(scenario, row) == kind]) for run in runs]
    rows = [row for _, _, acts in parts for row in acts]
    parts = [(run, state, [row for row in acts if "error" not in row and "frames" in row]) for run, state, acts in parts]
    good = [row for _, _, acts in parts for row in acts]
    timed = [row for _, state, acts in parts if state != "void" for row in acts]
    beside = "typing" if scenario == "zoom-type" else "stream" if scenario == "zoom-stream" else None  # what a run has beside its acts
    gave = [state for run, state, acts in parts if acts or (beside and isinstance(run.get(beside), dict))]

    def total(key, missing=None):
        values = [row.get(key, row.get(missing) if missing else None) for row in good]
        return sum(values) if values and all(isinstance(value, (int, float)) for value in values) else NOT_MEASURED

    def each(key, digits=1):
        return spread([row.get(key) for row in timed], digits) or NOT_MEASURED

    def per_act(key, of):
        """The mean and the max of a count over the acts, measured when each of them has it (as its total is)."""
        values = [row.get(key) for row in of]
        if not values or not all(isinstance(value, (int, float)) for value in values):
            return NOT_MEASURED
        return {"mean": round(sum(values) / len(values), 2), "max": max(values), "n": len(values)}

    if rows:
        cell.update(acts=len(rows), acts_measured=len(good))
    for key in ("frames", "size_mismatch_frames", "covered_frames", "dropped_frames", "blank_frames"):
        cell[key] = total(key)
    if cell["blank_frames"] != NOT_MEASURED:
        cell["blank_judged_frames"] = total("blank_judged_frames")
    cell.update(size_mismatch_frames_per_act=per_act("size_mismatch_frames", good), blank_frames_per_act=per_act("blank_frames", good))
    if "covered_frames_per_unzoom" in cell and cell["covered_frames_per_unzoom"] != NOT_APPLICABLE:
        cell["covered_frames_per_unzoom"] = per_act("covered_frames", [row for row in good if act_type(row) == "unzoom"])
    # A row of before `covered` (an older report, or terminal rows of 15 or 20 values) has its size mismatches alone.
    cell["wrong_picture_frames"] = total("wrong_picture_frames", missing="size_mismatch_frames")
    if cell["wrong_picture_frames"] != NOT_MEASURED and cell["covered_frames"] == NOT_MEASURED:
        cell["covered_not_measured"] = True
    # The acts of the row that took a wait, of those whose trace has the counter. A row of one act type: its own
    # count; a row of zooms and unzooms together (zoom-type, zoom-stream): one count for each type.
    taken = waits_of(timed)
    cell["wait_taken"] = taken[kind] if isinstance(taken, dict) and kind in taken else taken
    cell.update(lag_frames=each("lag_frames", 0), key_to_change_ms=each("key_to_change_ms"), key_to_final_ms=each("key_to_final_ms"),
                # The key's own turn: how long its `debug.key` call took. An upper bound: the call itself is in it.
                own_turn_ms=frame_spread([row.get("reply_ms") for row in timed], 1, count="n"),
                main_ms_per_frame=pooled([(row.get("main_ms_per_frame_values"), row.get("main_ms_per_frame")) for row in timed], 2, frames=True))
    stalls = [row.get("main_stalls") for row in timed]
    if stalls and all(isinstance(value, int) for value in stalls):
        cell["main_stalls"] = {"count": sum(stalls), "max_ms": max(row.get("main_stall_max_ms") or 0 for row in timed) if sum(stalls) else None}
    if scenario == "column" and kind != "close":
        cell.update(new_pane_empty_ms=each("new_pane_empty_ms"), new_pane_first_ink_ms=each("new_pane_first_ink_ms"))
    if scenario == "zoom-type":
        typed = [run["typing"] for run, state, _ in parts if state != "void" and isinstance(run.get("typing"), dict)]
        for place in ("rest", "zoom", "unzoom"):
            cell[f"key_to_glyph_ms_{place}"] = pooled([
                ([key.get("key_to_glyph_ms") for key in one.get("keys") or [] if isinstance(key, dict) and key.get("where") == place],
                 ((one.get("by_place") or {}).get(place) or {}).get("key_to_glyph_ms")) for one in typed])
    if scenario == "zoom-stream":
        streams = [run["stream"] for run, state, _ in parts if state != "void" and isinstance(run.get("stream"), dict)]
        for source in ("movie", "trace"):
            cell[f"stream_{source}_gap_ms"] = pooled([([act.get(f"{source}_gap_ms") for act in one.get("acts") or [] if isinstance(act, dict)],
                                                       one.get(f"{source}_gap_ms")) for one in streams])
            # Each run has one longest gap at rest: the p50 and the max are of the runs' values.
            cell[f"stream_{source}_gap_rest_ms"] = pooled([([(one.get("rest") or {}).get(f"{source}_gap_ms")], None) for one in streams])
    # A run with a build beside it: its counts are in the cells, and marked; its timings are in none. `timings`: what
    # the timing cells are of. With no other run they say VOID; with a run of no `host` they carry HOST_NOT_RECORDED.
    kept = [state for state in gave if state != "void"]
    if "void" in gave:
        cell.update(under_load_runs=gave.count("void"), counted_runs=len(gave))
    if gave:
        cell["timings"] = VOID if not kept else HOST_NOT_RECORDED if "not recorded" in kept else "clean"
    if gave and not kept:
        cell.update({key: VOID for key in cell if key in TIMINGS and cell[key] != NOT_APPLICABLE})
    return cell


def compare(labelled):
    """`--compare`: [(label, folder)] -> the document. `tables`: one for each scenario that has a report, its rows the
    cases in the table's order (`case_of`; `column` and `zoom` have a row for each kind of act that a report has),
    each row's `cells` the numbers of each label (`compare_cell`). `folders`: the reports that were read. `hosts`:
    each label's runs by their host (`hosts_of`: clean, void, not recorded, the highest load)."""
    labels, folders, found, hosts = [label for label, _ in labelled], {}, {}, {}
    for label, folder in labelled:
        files, runs = report_files(folder), []
        folders[label] = {"folder": folder, "reports": [path for path, _ in files]}
        for _, document in files:
            place, words, facts = case_of(document)
            case = found.setdefault(document["scenario"], {}).setdefault((place, words), {"facts": facts, "runs": {}})
            case["runs"].setdefault(label, []).extend(run for run in document["runs"] if isinstance(run, dict))
            runs += [run for run in document["runs"] if isinstance(run, dict)]
        hosts[label] = hosts_of(runs)
    tables = []
    for scenario in SCENARIOS + MORE_SCENARIOS:
        rows = []
        for (_, words), case in sorted((found.get(scenario) or {}).items(), key=lambda item: item[0]):
            seen = {act_kind(scenario, row) for runs in case["runs"].values() for run in runs for row in pane_acts(run)}
            # A case whose runs have no act at all (each one failed before its first key) still has a row.
            for kind in [kind for kind in KINDS.get(scenario, ("",)) if kind in seen] or [""]:
                rows.append({"case": words + (f" {KIND_WORDS[kind]}" if kind != "" else ""), "scenario": scenario, **case["facts"],
                             "acts_kind": kind or None, "other_acts": kind is None,
                             "cells": {label: compare_cell(scenario, kind, case["runs"].get(label) or []) for label in labels}})
        if rows:
            tables.append({"scenario": scenario, "columns": [{"key": key, "heading": heading} for key, heading in compare_columns(scenario)], "rows": rows})
    return {"tool": "scripts/measure/terminal-resize-atomic.py --compare", "labels": labels, "folders": folders, "hosts": hosts,
            "says": {NOT_MEASURED: "the label does not have the value: never 0, never blank",
                     NOT_APPLICABLE: "the row cannot have the value: a close makes no pane, and only an unzoom has a cover",
                     NOT_IN_THIS_APP: "the app has no wait for a terminal's frame: its terminal rows have 16 values",
                     VOID: "each run of the row had a build process beside it (`void_for_timings`): no timing of it is in the cell",
                     "under_load_runs": f"the counts of that many runs with a build beside them are in the cell's counts, of `counted_runs` ({UNDER_LOAD})",
                     "timings": f"what the timing cells are of: `clean` runs, runs with no record of the host ({HOST_NOT_RECORDED}: not to be trusted "
                                f"as clean), or none ({VOID}). A run with a build beside it is in no timing cell",
                     "timing_cells": sorted(TIMINGS), "count_cells": sorted(COUNTS),
                     "p50": "the lower middle of the pooled values (of each act, each frame, each typed key or each run's rest)",
                     "worst": "the `max` of key_to_final_ms",
                     "own_turn_ms": "the acts' reply_ms: how long the key's call took. An upper bound of the key's own turn: the call itself is in it",
                     "wait_taken": "wait_taken_acts of acts: the acts in which a terminal's `commit waits` went up, of the acts whose trace has the counter",
                     "covered_not_measured": "wrong_picture_frames is size_mismatch_frames alone: the rows have no `covered` value",
                     "pooled_from_run_summaries": SUMMARIES_NOTE},
            "tables": tables}


def cell_words(key, cell):
    """One cell of the compare table in words. A value that the label does not have is NOT MEASURED."""
    value, marks = cell.get(key), []
    if value is None or isinstance(value, str):
        return value or NOT_MEASURED
    if key == "runs":
        # How many of the runs failed, had a build beside them, and have no record of the host.
        absent = cell.get("runs_host_not_recorded")
        marks = [f"{count} {word}" for count, word in ((cell.get("runs_failed"), "failed"), (cell.get("runs_void"), "void")) if count]
        marks += [HOST_NOT_RECORDED if absent == value else f"{absent} {HOST_NOT_RECORDED}"] if absent else []
        words = str(value)
    elif key == "acts":
        words = str(value) if cell.get("acts_measured") == value else f"{cell.get('acts_measured')} of {value}"
    elif key == "blank_frames":
        words = f"{value} of {cell.get('blank_judged_frames')}"
    elif key == "main_stalls":
        words = f"{value['count']}, {value['max_ms']}" if value["count"] else "0"
    elif key == "wait_taken":
        words = f"{value['wait_taken_acts']}/{value['acts']}" if "wait_taken_acts" in value else waits_words(value)
    elif isinstance(value, dict):
        names = ("mean", "max") if "mean" in value else ("p50", "p95", "max") if "p95" in value else ("p50", "max")
        words = " / ".join(str(value.get(name, NOT_MEASURED)) for name in names) + (" *" if value.get("pooled_from_run_summaries") else "")
    else:
        words = str(value)
    if key == "wrong_picture_frames" and cell.get("covered_not_measured"):
        marks.append(f"covered {NOT_MEASURED}")
    if key in COUNTS and cell.get("under_load_runs"):
        # The counts of a run with a build beside it are in the cell: of each run of it, or of some.
        under, counted = cell["under_load_runs"], cell.get("counted_runs")
        marks.append(UNDER_LOAD if under == counted else f"{under} of {counted} runs {UNDER_LOAD}")
    if key in TIMINGS and cell.get("timings") == HOST_NOT_RECORDED:
        marks.append(HOST_NOT_RECORDED)
    return words + (f" ({'; '.join(marks)})" if marks else "")


def compare_words(document):
    """The compare document as GitHub tables, one for each scenario: a row for each case, a group of columns for each
    label in the order given. The notes after the tables are those that a cell needs."""
    bar = lambda text: str(text).replace("|", "\\|")  # noqa: E731
    lines, starred, no_pane = [], False, False
    # Each label's runs by their host: a build beside a run makes its timings void.
    for label in document["labels"]:
        hosts = document["hosts"][label]
        builds = ", ".join(f"{name} x{count}" for name, count in hosts["builds"].items())
        lines.append(f"- {label}: {hosts['runs']} run{'' if hosts['runs'] == 1 else 's'}, {hosts['clean']} clean, {hosts['void']} void"
                     + (f" (build beside: {builds})" if builds else "")
                     + (f", {hosts['host_not_recorded']} {HOST_NOT_RECORDED}" if hosts["host_not_recorded"] else "")
                     + f", max load {hosts['load_max'] if isinstance(hosts['load_max'], (int, float)) else NOT_MEASURED}")
    lines.append("")
    for part in document["tables"]:
        heads = ["case"] + [f"{label}: {column['heading']}" for label in document["labels"] for column in part["columns"]]
        lines += [f"### {part['scenario']}", "", "| " + " | ".join(bar(head) for head in heads) + " |", "|" + " --- |" * len(heads)]
        for row in part["rows"]:
            words = [cell_words(column["key"], row["cells"][label]) for label in document["labels"] for column in part["columns"]]
            starred, no_pane = starred or any(" *" in word for word in words), no_pane or NOT_APPLICABLE in words
            lines.append("| " + " | ".join(bar(word) for word in [row["case"]] + words) + " |")
        lines.append("")
    cells = "\n".join(line for line in lines if line.startswith("| "))
    lines.append(f"{NOT_MEASURED}: the label does not have the value.")
    if no_pane:
        lines.append(f"{NOT_APPLICABLE}: the row cannot have the value (a close makes no pane; only an unzoom has a cover).")
    if NOT_IN_THIS_APP in cells:
        lines.append(f"{NOT_IN_THIS_APP}: the app has no wait for a terminal's frame (its terminal rows have 16 values).")
    if VOID in cells:
        lines.append(f"{VOID}: each run of the row had a build process beside it, so no timing of it is given.")
    if UNDER_LOAD in cells:
        lines.append(f"{UNDER_LOAD}: the counts of a run with a build process beside it are in the cell (its timings are in none).")
    if HOST_NOT_RECORDED in cells:
        lines.append(f"{HOST_NOT_RECORDED}: a run of the cell has no record of what ran beside it (an older take), so its timings are not known to be clean.")
    lines.append("own turn ms: how long each key's call took, an upper bound of the key's own turn (the call itself is in it). "
                 "wait taken: the acts in which a terminal's `commit waits` went up, of the acts whose trace has the counter.")
    if starred:
        lines.append(f"`*`: {SUMMARIES_NOTE}.")
    return "\n".join(lines)


def compare_main(opts):
    """`--compare LABEL=DIR ...`: prints the tables, and writes them (--compare-md) and their cells (--compare-out)."""
    labelled = []
    for word in opts.compare:
        label, equals, folder = word.partition("=")
        folder = os.path.expanduser(folder)
        if not equals or not label or not folder or label in [seen for seen, _ in labelled]:
            print(f"terminal-resize-atomic: --compare takes LABEL=DIR, each label once: `{word}`", file=sys.stderr)
            return 3
        if not os.path.isdir(folder):
            print(f"terminal-resize-atomic: --compare {label}: no folder at {folder}", file=sys.stderr)
            return 3
        labelled.append((label, folder))
    document = compare(labelled)
    for label, folder in labelled:
        if not document["folders"][label]["reports"]:
            print(f"terminal-resize-atomic: --compare {label}: no report of this script in {folder} or its subfolders", file=sys.stderr)
            return 3
    words = compare_words(document)
    print(words, flush=True)
    if opts.compare_out:
        with open(opts.compare_out, "w") as f:
            json.dump(document, f, indent=1)
    if opts.compare_md:
        with open(opts.compare_md, "w") as f:
            f.write(words + "\n")
    return 0


def start_stress(opts):
    """--stress N: the app launched and loaded as scripts/cmux-next/large-session-bench.py loads its `large` arm
    (its own `Arm`: `launch`, `seed` (`cmux dev stress-mock seed` for the mock Codex chats and their terminals, then
    lane chat workspaces up to N), `start_turns` (`stress-mock run`: the mock chats take turns while the scenarios
    run)). Returns (the arm, the turns' driver and log, what load there is). No cargo here: the mock is --mock, or a
    built one of MOCK_PATHS."""
    folder = os.path.join(HERE, "..", "cmux-next")
    sys.path.insert(0, os.path.abspath(folder))
    spec = importlib.util.spec_from_file_location("large_session_bench_for_terminal_resize_atomic", os.path.join(folder, "large-session-bench.py"))
    bench = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(bench)
    mock = opts.mock or next((os.path.expanduser(path) for path in MOCK_PATHS if os.path.isfile(os.path.expanduser(path))), None)
    if not mock or not os.path.isfile(mock):
        raise SystemExit(f"terminal-resize-atomic: --stress needs a built {bench.MOCK_NAME}: --mock PATH (none at {MOCK_PATHS}; this script compiles nothing)")
    words = argparse.Namespace(app=os.path.abspath(opts.app), out=os.path.join(opts.out, "stress"), config_bytes=160_000, mock_pool=False,
                               seed_timeout=opts.stress_seed_timeout, chiefs=5, fixture_lanes=50, rate=2.0, fixture_arms="", mix_browser_share=None,
                               lanes="none", only_lanes="", large_agents=opts.stress_agents)
    os.makedirs(words.out, exist_ok=True)
    arm = bench.Arm("stress", words, bench.load("scale-fixture-bench"), mock, opts.stress, opts.stress_agents)
    load = {"workspaces_wanted": opts.stress, "mock_agents_wanted": opts.stress_agents, "mock": mock,
            "load_average_before_the_launch": [round(v, 2) for v in os.getloadavg()]}
    began = clock()
    arm.launch()
    try:
        # `stress-mock seed` talks to the app's acpmux, which comes up some seconds after the app's own socket.
        with open(os.path.join(arm.bench.app, "Contents", "Info.plist"), "rb") as f:
            bundle = plistlib.load(f).get("CFBundleIdentifier")
        mux = os.path.join(arm.cli_env()["HOME"], ".acpmux", "builds", str(bundle), "acpmux.sock")
        waited = clock()
        while not os.path.exists(mux) and clock() - waited < 90:
            time.sleep(0.5)  # sleep-ok: the app's acpmux socket, 90 s at most
        load["acpmux_socket"] = {"path": mux, "there": os.path.exists(mux), "waited_s": round(clock() - waited, 1)}
        arm.seed()
        seed = arm.report.get("seed") or {}
        driver, log = arm.start_turns(opts.stress_turn_seconds, "terminal-resize-atomic")
        time.sleep(5)  # sleep-ok: the first turns of the mock chats run before the first take
        load.update(workspaces=seed.get("workspaces"), workspaces_made=seed.get("workspaces_made"), seed=seed.get("mock"),
                    lane_workspaces=seed.get("lane_workspaces"), mock_chats=arm.report["agents"].get("chats"),
                    launch_and_seed_seconds=round(clock() - began, 1), turns_running=bool(driver),
                    turns=f"stress-mock run --rate {words.rate} for {opts.stress_turn_seconds} s at most" if driver else "none: no mock chat was made",
                    load_average_after_the_seed=[round(v, 2) for v in os.getloadavg()])
        arm.note_agents("before the scenarios")
        load["mock_agents_running"] = arm.report["agents"]["phases"]["before the scenarios"]
        if not load.get("mock_chats") or (load.get("workspaces") or 0) < opts.stress:
            load["not_as_asked"] = (f"the load is not what --stress asked: {load.get('workspaces')} workspaces of {opts.stress}, "
                                    f"{load.get('mock_chats')} mock chats of {opts.stress_agents}: {str((seed.get('mock') or {}).get('error') or '')[:300]}")
            print(f"terminal-resize-atomic: STRESS {load['not_as_asked']}", flush=True)
    except BaseException:
        arm.end()
        raise
    return arm, driver, log, load


def find_ffmpeg():
    home = os.path.expanduser("~")
    return shutil.which("ffmpeg", path=os.environ.get("PATH", "") + f":{home}/.local/bin:/opt/homebrew/bin:/usr/local/bin")


def attach_socket(films_module, word):
    """The control socket of an app that runs: `word` is a socket's path, or a tag."""
    if os.path.exists(word):
        return word
    found = [path for path in films_module.bench_launch.socket_candidates(word) if os.path.exists(path)]
    if not found:
        raise SystemExit(f"terminal-resize-atomic: no socket for `{word}` (not a path, and no socket of that tag: "
                         f"{films_module.bench_launch.socket_candidates(word)})")
    return found[0]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app")
    parser.add_argument("--attach", metavar="TAG_OR_SOCKET")
    parser.add_argument("--analyze", metavar="TAKE_JSON")
    parser.add_argument("--compare", nargs="+", metavar="LABEL=DIR",
                        help="no app: one table for each scenario from the reports under each DIR (an --out folder of earlier runs), a group of columns for each label")
    parser.add_argument("--compare-out", metavar="FILE.json", help="--compare: the cells as numbers")
    parser.add_argument("--compare-md", metavar="FILE.md", help="--compare: the tables as printed")
    parser.add_argument("--scenario", default="column", choices=SCENARIOS + MORE_SCENARIOS + ("all",))
    parser.add_argument("--repeats", type=int, default=5,
                        help="zoom-type, zoom-stream: zooms (each with its unzoom) in one run; key-resize: presses each way; divider-drag, window-resize: strokes out and back")
    parser.add_argument("--stress", type=int, nargs="?", const=1500, default=0, metavar="N",
                        help="load the app with N workspaces of mock agents first, as large-session-bench.py does (1500 with no N); needs --app")
    parser.add_argument("--stress-agents", type=int, default=200, help="--stress: mock Codex chats (large-session-bench.py --large-agents)")
    parser.add_argument("--stress-seed-timeout", type=float, default=1500)
    parser.add_argument("--stress-turn-seconds", type=int, default=900, help="--stress: how long the mock chats take turns (ended with the run)")
    parser.add_argument("--mock", help="--stress: a built cmux-mock-codex")
    parser.add_argument("--hang-threshold-ms", type=int, default=0, help="CMUX_NEXT_HANG_THRESHOLD_MS of the launched app (0: the app's own, 50); not with --stress")
    parser.add_argument("--host-sample-s", type=float, default=3, help="how often a take reads the host's load and its build processes (`host` in each run)")
    parser.add_argument("--app-env", action="append", default=[], metavar="KEY=VALUE",
                        help="one more environment value of the launched app (repeat it), in each run's facts as `app_env`; not with --stress")
    parser.add_argument("--creates", type=int, default=20, help="create-split: how many times the maker key goes before the split")
    parser.add_argument("--create-gap-ms", type=float, default=30, help="create-split: from one maker key to the next, and from the last to the split key")
    parser.add_argument("--program", default="shell", choices=PROGRAMS)
    parser.add_argument("--split-verb", choices=("splitDown", "splitRight"),
                        help="splitRight: the second terminal is made beside the first (column: its splits are Cmd-D), so a zoom, a split and a close change a terminal's width and its wrapped lines reflow")
    parser.add_argument("--appearance", choices=("light", "dark"), help="the launched app's own appearance (`debug.appearance`), set before the first run; needs --app")
    parser.add_argument("--reduce-motion", action="store_true",
                        help="the launched app's Reduce Motion on (`debug.motion` `reduce`): a change shows with no motion, and each frame is judged all the same; needs --app")
    parser.add_argument("--wrapped-lines", type=int, default=1, help="how many lines of 321 characters the set-up of each terminal prints (numbered when more than 1)")
    parser.add_argument("--repaint-ms", type=float, default=40)
    parser.add_argument("--gap-ms", type=float, default=200)
    parser.add_argument("--settle-ms", type=float, default=1200)
    parser.add_argument("--act-window-ms", type=float, default=1000)
    parser.add_argument("--splits", type=int, default=7)
    parser.add_argument("--runs", type=int, default=1)
    parser.add_argument("--tolerance-px", type=float, default=0, help="0 = 1 pixel, or the backing scale if that is more")
    parser.add_argument("--window", default="40,40,1440,900", help="x,y,width,height of the launched app's window")
    parser.add_argument("--mbps", type=int, default=60)
    parser.add_argument("--no-movie", action="store_true")
    parser.add_argument("--out", default=None)
    opts = parser.parse_args()
    if opts.compare:
        return compare_main(opts)
    ffmpeg = find_ffmpeg()
    if opts.analyze:
        with open(opts.analyze) as f:
            take = json.load(f)
        folder = os.path.dirname(os.path.abspath(opts.analyze))
        report = measure(take, folder, ffmpeg)
        report["run"] = take.get("run", 1)
        print(table(report))
        print(summary(report, report["run"]), flush=True)
        whole = os.path.join(folder, str(take.get("name")).split(".run")[0] + ".json")
        if os.path.exists(whole):
            with open(whole) as f:
                document = json.load(f)
            document["runs"] = [report if run.get("run") == report["run"] else run for run in document.get("runs") or []]
            document["totals"] = all_totals(document["runs"])
            with open(whole, "w") as f:
                json.dump(document, f, indent=1)
        return 1 if report["failures"] else 0
    if bool(opts.app) == bool(opts.attach) or not opts.out:
        print("terminal-resize-atomic: one of --app and --attach, and --out", file=sys.stderr)
        return 3
    opts.out = os.path.abspath(opts.out)
    os.makedirs(opts.out, exist_ok=True)
    films_module = films()
    launcher, app, arm, driver, log = films_module.bench_launch, None, None, None, None
    scratch = tempfile.mkdtemp(prefix="terminal-resize-atomic-")
    opts.typing_probe = None
    if any("=" not in pair for pair in opts.app_env):
        parser.error("--app-env takes KEY=VALUE")
    opts.app_env = dict(pair.split("=", 1) for pair in opts.app_env)
    if opts.app_env and (opts.stress or not opts.app):
        parser.error("--app-env needs --app and no --stress: this script does not launch the app otherwise")
    if (opts.appearance or opts.reduce_motion) and not opts.app:
        parser.error("--appearance and --reduce-motion change the app: they need --app (an app that this script launched)")
    if opts.stress and not opts.app:
        print("terminal-resize-atomic: --stress launches and loads the app: it needs --app", file=sys.stderr)
        return 3
    if opts.app:
        if not os.path.isdir(opts.app):
            print(f"terminal-resize-atomic: no app at {opts.app}", file=sys.stderr)
            return 3
    if opts.stress:
        arm, driver, log, load = start_stress(opts)
        rpc, facts = arm.bench.rpc, {"app": arm.bench.app, "tag": arm.bench.tag, "launched": True, "stress": load}
    elif opts.app:
        env = {"CMUX_NEXT_INPUT_JOURNAL": "1"}
        if opts.hang_threshold_ms:
            env["CMUX_NEXT_HANG_THRESHOLD_MS"] = str(opts.hang_threshold_ms)
        env.update(opts.app_env)
        if opts.scenario == "zoom-type":
            # The app's own key-to-frame marks (TypingLatencyProbe): one CSV row for each debug.key of this launch.
            opts.typing_probe = os.path.join(opts.out, "typing-probe.csv")
            if os.path.exists(opts.typing_probe):
                os.remove(opts.typing_probe)
            env["CMUX_NEXT_TYPING_PROBE"] = opts.typing_probe
        app = launcher.BenchApp(os.path.abspath(opts.app), out=opts.out, env=env,
                                window=tuple(int(v) for v in opts.window.split(",")), log_name="app.log")
        if opts.scenario == "zoom-type":
            # A cursor that does not blink: a blink is a change of the cells that the typed key is read from.
            # (BenchApp gives the app this file as its Ghostty config, CMUX_NEXT_GHOSTTY_CONFIG; it is made at the launch.)
            with open(os.path.join(app.scratch, "ghostty"), "a") as f:
                f.write("cursor-style-blink = false\n")
        app.launch()
        rpc, facts = app.rpc, {"app": app.app, "tag": app.tag, "launched": True, "app_env": dict(opts.app_env)}
    else:
        path = attach_socket(films_module, opts.attach)
        rpc, facts = films_module.STRESS.socket_rpc(path), {"socket": path, "launched": False}
    reports, status = [], 0
    try:
        hooks = rpc("debug.motion", {"action": "read"})
        if not isinstance(hooks, dict) or "speed" not in hooks:
            print(f"terminal-resize-atomic: the app has no `debug.motion` (a debug or a bench build has it): {str(hooks)[:300]}", file=sys.stderr)
            return 3
        if opts.appearance:
            facts["appearance"] = rpc("debug.appearance", {"mode": opts.appearance})
            if not isinstance(facts["appearance"], dict) or facts["appearance"].get("effective") != opts.appearance:
                print(f"terminal-resize-atomic: the app is not {opts.appearance}: {str(facts['appearance'])[:300]}", file=sys.stderr)
                return 3
            time.sleep(1.5)  # sleep-ok: the terminals' theme of the new appearance is loaded before the first take
        if opts.reduce_motion:
            said = rpc("debug.motion", {"action": "reduce", "value": True})
            facts["reduce_motion"] = said.get("reduce_motion") if isinstance(said, dict) else str(said)[:200]
            if facts["reduce_motion"] is not True:
                print(f"terminal-resize-atomic: the app's Reduce Motion is not on: {facts['reduce_motion']}", file=sys.stderr)
                return 3
        scenarios = SCENARIOS if opts.scenario == "all" else (opts.scenario,)
        for scenario in scenarios:
            program = {"zoom-type": "shell", "zoom-stream": "stream"}.get(scenario, opts.program)
            base = f"{scenario}-{program}" + (f"-{opts.repaint_ms:g}ms" if opts.repaint_ms != 40 and program in ("eraser", "altscreen") else "")
            runs = []
            for run in range(1, opts.runs + 1):
                name = base + (f".run{run}" if run > 1 else "")
                maker = Take(rpc, films_module, opts, scenario, name, scratch)
                try:
                    take = maker.run(program)
                    take["run"] = run
                    with open(os.path.join(opts.out, name + ".take.json"), "w") as f:
                        json.dump(take, f, indent=1)
                    report = measure(take, opts.out, ffmpeg)
                except RunFailed as error:
                    report = {"scenario": scenario, "program": program, "name": name, "acts": maker.acts, "totals": {}, "failures": [str(error)]}
                report["run"] = run
                runs.append(report)
                print(table(report))
                print(summary(report, run), flush=True)
                status = 1 if report["failures"] else status
            if opts.stress:
                facts["stress"]["load_average_after_the_scenario"] = [round(v, 2) for v in os.getloadavg()]
                arm.note_agents(f"after {scenario}")
                facts["stress"]["mock_agents_running_after"] = arm.report["agents"]["phases"][f"after {scenario}"]
                facts["stress"]["workspaces_after"] = arm.count("workspaces")
            document = {"tool": "scripts/measure/terminal-resize-atomic.py", "scenario": scenario, "program": program,
                        "repaint_ms": opts.repaint_ms if program in ("eraser", "altscreen") else None, "gap_ms": opts.gap_ms,
                        "splits": opts.splits if scenario == "column" else None,
                        "repeats": opts.repeats if scenario in MORE_SCENARIOS else None, "split_verb": opts.split_verb,
                        "wrapped_lines": opts.wrapped_lines, **facts, "host": launcher.host_facts(),
                        "ffmpeg": ffmpeg or "none", "totals": all_totals(runs), "runs": runs}
            with open(os.path.join(opts.out, base + ".json"), "w") as f:
                json.dump(document, f, indent=1)
            reports.append(document)
        if opts.stress and facts["stress"].get("not_as_asked"):
            status = 1  # the numbers are written, and are of a lighter load than the one asked for
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
        if arm:
            try:
                arm.end_turns(driver, log, wait=1)  # the driver that this script started, by its own pid
            finally:
                arm.end()  # the mock chats cleared, then the app that this script launched
        if app:
            app.stop()  # only the app that this script launched
    return status


if __name__ == "__main__":
    sys.exit(main())
