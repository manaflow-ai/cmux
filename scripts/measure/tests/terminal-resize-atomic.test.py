#!/usr/bin/env python3
"""scripts/measure/terminal-resize-atomic.py: the numbers of a take, from a made-up trace. No app.

A split at 60 Hz whose old terminal keeps a picture of its old size for 3 frames, and whose new pane has no terminal
picture for 2 frames: the act's row must say 3 and 2. A split whose terminals are right in the change's frame must say
0. A key after which no pane rect changes must fail the take, never give a zero.

A terminal row of 15, 16, 17, 19 or 20 values: `covered` is the 16th value of a row of 16, 17 or 19, `commit waits` the 17th
of a row of 17 (a row of 16 is of an app that has no such wait: NOT IN THIS APP), and the pause values are those of a
row of 20 only. A sample's `busy` is the main time of its frame. `--compare` reads report folders that the test makes
with `measure` in a temporary folder: a value that a label does not have must print as NOT MEASURED.

The host beside a take: the test gives the script a made-up list of processes in place of `ps`. A build process in a
sample makes the run void for timings: `--compare` leaves its timings out and keeps its counts, marked. A report with
no `host` is not trusted as clean.

Run: python3 -I scripts/measure/tests/terminal-resize-atomic.test.py"""
import contextlib, importlib.util, io, json, os, sys, tempfile, threading, unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location("terminal_resize_atomic_under_test", os.path.join(HERE, "..", "terminal-resize-atomic.py"))
TOOL = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(TOOL)
FRAME, NM, NO = 1000 / 60, TOOL.NOT_MEASURED, TOOL.NOT_IN_THIS_APP


def pane(name, y, height):
    # [pane, x, y, w, h, alpha, z, fx, fy, fw, fh, cw, ch, header, cx, cy, cw, ch]
    return [name, 0, y, 800, height, 1.0, 0, 0, y, 800, height, 800, height, 1.0, 0, y, 800, height]


def terminal(y, height, shown, presenter="-"):
    # [x, y, w, h, shown w px, shown h px, frames, 5 counters, owned, presenter, host frame]
    return [0, y + 30, 800, height - 30, shown[0], shown[1], 1, 0, 0, 0, 0, 0, 1, presenter, "shown"]


def trace(late, empty, change=True, layer=False):
    """60 frames; the key is at frame 19.5 and the split shows in the sample of tick 21. The old terminal waits `late`
    frames (with `layer`: its layer keeps its old size too, as the app's does); the new pane's terminal has no picture
    for `empty` frames."""
    samples = []
    for index in range(60):
        if index < 21 or not change:
            rows, terminals = [pane("a", 0, 600)], [terminal(0, 600, (800, 570))]
        else:
            waits = index < 21 + late
            rows = [pane("a", 0, 300), pane("b", 300, 300), pane("parked", 100000, 300)]
            rows[2][7] = -99772  # a pane of a workspace that is not shown: far out of the window
            terminals = [terminal(0, 600 if waits and layer else 300, (800, 570) if waits else (800, 270), "request" if waits else "-"),
                         terminal(300, 300, (0, 0) if index < 21 + empty else (800, 270))]
        samples.append({"t": round(index * FRAME, 2), "panes": rows, "terminal": terminals})
    return {"t0_s": 100.0, "refresh_ms": FRAME, "samples": samples}


def take(motion=None):
    return {"acts": [{"label": "split 1", "chord": "cmd+shift+d", "change": 1, "sent_s": 100.0 + 19.5 * FRAME / 1000, "motion_ms": motion}], "scale": 1}


def more(made, values):
    """The trace with `values(frame index, row index)` (a list) after `host frame` of each terminal row."""
    for index, sample in enumerate(made["samples"]):
        for at, row in enumerate(sample["terminal"]):
            row += values(index, at)
    return made


def busy(made, values):
    """The trace with `busy` = `values(frame index)` in each sample but the first (it has no sample before it)."""
    for index, sample in enumerate(made["samples"][1:], 1):
        sample["busy"] = values(index)
    return made


def new_app(late=3):
    """A trace of an app with the newer trace and without the fix: rows of 16 values and `busy`. The old terminal
    waits `late` frames (21 on) and is covered in the frames 23 to 27; the main time is 9 ms in the frames 21 to 23,
    2 ms in 24, 5 ms in 40, else 1 ms."""
    return busy(more(trace(late, 0), lambda index, at: [1 if at == 0 and 23 <= index < 28 else 0]),
                lambda index: 9.0 if 21 <= index <= 23 else 2.0 if index == 24 else 5.0 if index == 40 else 1.0)


def keyed(reply):
    """The split's act with the time that its key's call took."""
    return [dict(act, reply_ms=reply) for act in take()["acts"]]


def closing(new=False):
    """(a trace, its acts): the frames of `trace(0, 0)` from the last to the first, so 2 panes and then one from frame
    39 on. The close key is at frame 37.5. `new`: rows of 16 values, none covered, and 1 ms of `busy`."""
    made = trace(0, 0)
    made["samples"].reverse()
    for index, sample in enumerate(made["samples"]):
        sample["t"] = round(index * FRAME, 2)
    if new:
        busy(more(made, lambda index, at: [0]), lambda index: 1.0)
    return made, [{"label": "close 1", "chord": "cmd+w", "change": -1, "sent_s": 100.0 + 37.5 * FRAME / 1000}]


def fixed_app():
    """(a trace of the fixed app, its acts): rows of 17 values, none covered. The frames of `trace(0, 0)` and then
    those of `closing()`: a split in frame 21 (its key at 19.5) and a close in frame 99 (its key at 97.5). `commit
    waits` of the first terminal goes from 0 to 1 in the split's frame and stays 1; the new terminal has 2 from its
    first frame. So the split took a wait (1 and 2 ticks) and the close did not."""
    made, (tail, close) = trace(0, 0), closing()
    for index, sample in enumerate(tail["samples"]):
        sample["t"] = round((60 + index) * FRAME, 2)
    made["samples"] += tail["samples"]
    close[0]["sent_s"] += 60 * FRAME / 1000
    return more(made, lambda index, at: [0, (1 if index >= 21 else 0) if at == 0 else 2]), keyed(25.0) + close


def host_of(*samples, load=1.5):
    """A take's record of the host, as `Take.run` keeps it, from a made-up list of processes in place of `ps`.
    `samples`: (the script's clock, the names of the processes that run then); the 1-minute load of each is `load`.
    The take started at 99.9, with a load of 1.0, and ended with a load of 2.0."""
    made = []
    for at, names in samples:
        with mock.patch.object(TOOL, "process_names", lambda names=names: list(names)), mock.patch.object(os, "getloadavg", lambda: (load, 1.0, 0.5)):
            made.append(dict(TOOL.host_sample(), t_s=at))
    return {"sample_s": 3, "started_at": 1796601600.0, "started_at_utc": "2026-12-07T00:00:00Z", "started_s": 99.9, "load_before": [1.0, 1.0, 0.5],
            "samples": made, "ended_at": 1796601603.0, "ended_at_utc": "2026-12-07T00:00:03Z", "ended_s": 102.9, "load_after": [2.0, 1.2, 0.6]}


CLEAN = {"build_samples": 0, "load_max": 1.0}  # `host` of a run of a report with no build beside it


def run_of(folder, name, parts, run=1, **facts):
    """The report of one run, as `measure` makes it from a take's files in `folder`. `parts`: (a trace, its acts) for
    each trace of the take (2 of them: the `two traces` way of `column`)."""
    made = {"scenario": "column", "program": "shell", "name": name, "scale": 1, "run": run, "acts": [], "segments": [], **facts}
    os.makedirs(folder, exist_ok=True)
    for index, (frames, acts) in enumerate(parts):
        file = name + (".trace.json" if not index else f".trace{index + 1}.json")
        with open(os.path.join(folder, file), "w") as f:
            json.dump(frames, f)
        made["segments"].append({"trace_file": file, "trace_start_s": [frames["t0_s"] - 0.01, frames["t0_s"]],
                                 "first_act": len(made["acts"]), "acts_end": len(made["acts"]) + len(acts)})
        made["acts"] += acts
    with open(os.path.join(folder, name + ".take.json"), "w") as f:
        json.dump(made, f)
    report = TOOL.measure(made, folder, None)
    report["run"] = run
    return report


def report_of(folder, base, runs, **facts):
    """The report file of some runs in `folder`, as `main` writes it."""
    document = {"tool": "scripts/measure/terminal-resize-atomic.py", "scenario": runs[0]["scenario"], "program": runs[0]["program"], "repaint_ms": None,
                **facts, "totals": TOOL.all_totals(runs), "runs": runs}
    with open(os.path.join(folder, base + ".json"), "w") as f:
        json.dump(document, f, indent=1)
    return document


class Numbers(unittest.TestCase):
    def test_a_terminal_that_waits_3_frames(self):
        report = TOOL.analyze(trace(3, 2), take(101.0))
        self.assertEqual(report["failures"], [])
        row = report["acts"][0]
        self.assertEqual((row["lag_frames"], row["size_mismatch_frames"], row["request_frames"], row["px_mismatch_frames"]), (3, 3, 3, 3))
        self.assertEqual((row["layer_mismatch_frames"], row["empty_pane_frames"], row["panes"], row["dropped_frames"]), (0, 2, "1 -> 2", 0))
        self.assertAlmostEqual(row["lag_ms"], 3 * FRAME, delta=0.1)
        # A frame's time is its tick's time plus one interval.
        self.assertAlmostEqual(row["key_to_change_ms"], 2.5 * FRAME, delta=0.1)
        self.assertAlmostEqual(row["key_to_settled_ms"], 5.5 * FRAME, delta=0.1)
        self.assertEqual(row["final_by"], "the app's layout span")
        self.assertAlmostEqual(row["key_to_final_ms"], 2.5 * FRAME + 101.0, delta=0.1)
        self.assertEqual((TOOL.totals_of(report["acts"])["max_lag_frames"], report["stats"]["rest_size_mismatch_frames"]), (3, 0))

    def test_a_layer_that_keeps_its_old_size_is_a_mismatch(self):
        row = TOOL.analyze(trace(4, 0, layer=True), take())["acts"][0]
        self.assertEqual((row["lag_frames"], row["layer_mismatch_frames"], row["px_mismatch_frames"], row["mismatched_terminals"]), (4, 4, 0, 1))

    def test_terminals_right_in_the_change_frame(self):
        row = TOOL.analyze(trace(0, 0), take())["acts"][0]
        self.assertEqual((row["lag_frames"], row["size_mismatch_frames"], row["empty_pane_frames"], row["motion_ms"]), (0, 0, 0, None))
        self.assertEqual(row["key_to_settled_ms"], row["key_to_change_ms"])

    def test_no_change_is_a_failure_not_a_zero(self):
        report = TOOL.analyze(trace(0, 0, change=False), take())
        self.assertIn("did not change", report["failures"][0])
        self.assertEqual(TOOL.totals_of(report["acts"])["acts_measured"], 0)

    def test_a_wrong_pane_count_over_the_trace_fails(self):
        wrong = take()
        wrong["acts"][0]["change"] = -1
        self.assertIn("pane count went 1 -> 2", TOOL.analyze(trace(0, 0), wrong)["failures"][0])

    def test_a_missed_display_frame_is_counted(self):
        made = trace(3, 0)
        del made["samples"][22]
        self.assertEqual(TOOL.analyze(made, take())["acts"][0]["dropped_frames"], 1)

    def test_a_resize_that_moves_a_pane_in_each_frame(self):
        # key-resize, divider-drag: no pane is made or closed. Two presses; after each the pane grows 10 points a
        # frame for 4 frames. In the first press the terminal waits 2 frames for a frame of its new size.
        samples = []
        for index in range(60):
            grown = 10 * (min(max(index - 20, 0), 4) + min(max(index - 40, 0), 4))
            waits = 21 <= index < 23
            samples.append({"t": round(index * FRAME, 2), "panes": [pane("a", 0, 300 + grown), pane("b", 300 + grown, 300 - grown)],
                            "terminal": [terminal(0, 300 + grown, (800, 270 + (0 if waits else grown)), "request" if waits else "-"),
                                         terminal(300 + grown, 300 - grown, (800, 270 - grown))]})
        acts = [{"label": f"grow {n + 1}", "chord": "ctrl+shift+l", "change": 0, "sent_s": 100.0 + at * FRAME / 1000, "motion_ms": None}
                for n, at in enumerate((19.5, 39.5))]
        acts[1].update(label="drag out 1", by="debug.mouse", stroke_ms=500.0)
        report = TOOL.analyze({"t0_s": 100.0, "refresh_ms": FRAME, "samples": samples}, {"acts": acts, "scale": 1})
        self.assertEqual(report["failures"], [])
        first, second = report["acts"]
        self.assertEqual((first["panes"], first["size_mismatch_frames"], first["request_frames"], first["lag_frames"]), ("2 -> 2", 2, 2, 2))
        self.assertEqual((second["size_mismatch_frames"], second["stroke_ms"], "reply_ms" in second), (0, 500.0, False))
        # The pane moves in the frames 21 to 24: the act is settled in the frame after its last move, 4 after its change.
        self.assertAlmostEqual(first["key_to_settled_ms"] - first["key_to_change_ms"], 4 * FRAME, delta=0.1)

    def test_the_scripts_clock_is_the_traces_clock_on_an_older_python(self):
        # A key's time is compared with its trace's `t0_s`, the Mac's uptime. The system Python 3.9.6 counts
        # `time.monotonic()` from its own first read, so the script reads the uptime clock itself.
        with mock.patch.object(TOOL.time, "CLOCK_UPTIME_RAW", 8, create=True), \
                mock.patch.object(TOOL.time, "clock_gettime", lambda which: {8: 140242.5}[which], create=True), \
                mock.patch.object(TOOL.time, "monotonic", lambda: 4.69):
            self.assertEqual(TOOL.clock(), 140242.5)
            self.assertEqual(TOOL.host_clock("started")["started_s"], 140242.5)
        # A system with no such clock: the monotonic one.
        real = getattr(TOOL.time, "CLOCK_UPTIME_RAW", None)
        try:
            if real is not None:
                del TOOL.time.CLOCK_UPTIME_RAW
            with mock.patch.object(TOOL.time, "monotonic", lambda: 4.69):
                self.assertEqual(TOOL.clock(), 4.69)
        finally:
            if real is not None:
                TOOL.time.CLOCK_UPTIME_RAW = real

    def test_a_window_resize_drags_the_corner_and_lets_the_button_go(self):
        # window-resize: the button goes down on the bottom-right corner, the corner goes 160 points left and back, one
        # request a step, and up after each stroke. The made-up window follows the pointer while the button is down.
        def corner_take(follows, short=False):
            state = {"width": 1000.0, "down": False, "grab": None, "sent": []}

            def rpc(method, params):
                state["sent"].append((method, params.get("action")))
                if method == "debug.window_frame":
                    if "frame" in params:
                        state["width"] = params["frame"][2]
                    return {"frame": [40, 60, state["width"], 700.0]}
                if params["action"] in ("down", "up"):
                    state["down"] = params["action"] == "down"
                    state["grab"] = None
                elif state["down"] and follows:
                    # AppKit's resize begins at the first move: the window goes from there (`short`: that move is lost).
                    state["grab"] = state["grab"] if state["grab"] is not None else (params["x"] - state["width"] if short else -1)
                    state["width"] = params["x"] - state["grab"]
                elif state["down"]:
                    state["width"] -= 1  # a window that hardly follows (60 points of 160), and stays there
                return {}
            made = object.__new__(TOOL.Take)
            made.rpc, made.acts = rpc, []
            made.films, made.opts = mock.Mock(DRAG_RATE=120), mock.Mock(repeats=1, settle_ms=0)
            return made, state
        with mock.patch.object(TOOL, "wait_until"), mock.patch.object(TOOL.time, "sleep"):
            made, state = corner_take(follows=True)
            made.window_resize()
            self.assertEqual([(act["label"], act["window_width"], act["steps"], act["change"], "reply_ms" in act) for act in made.acts],
                             [("window narrower 1", [1000.0, 840.0], 60, 0, False), ("window wider 1", [840.0, 1000.0], 60, 0, False)])
            self.assertEqual((state["down"], sum(1 for sent in state["sent"] if sent == ("debug.mouse", "drag"))), (False, 120))
            self.assertIn("window-resize", TOOL.RESIZE_SCENARIOS)
            # A window that does not follow its corner fails the take, and the button is up again.
            made, state = corner_take(follows=False)
            with self.assertRaises(TOOL.RunFailed) as failed:
                made.window_resize()
            self.assertIn("did not follow its corner", str(failed.exception))
            # ... and the window has its first frame again: the next take starts where this one did.
            self.assertEqual((state["down"], len(made.acts), state["width"], state["sent"][-1]), (False, 1, 1000.0, ("debug.window_frame", None)))
            # A window that begins its resize at the first move goes a few points less than the pointer: no failure.
            made, state = corner_take(follows=True, short=True)
            made.window_resize()
            self.assertEqual([[round(width, 1) for width in act["window_width"]] for act in made.acts], [[1000.0, 842.7], [842.7, 1000.0]])

    def test_a_terminal_goes_to_the_pane_with_the_nearest_corner(self):
        panes, _, loose = TOOL.frame_state({"panes": [pane("a", 0, 300), pane("b", 300, 300)],
                                            "terminal": [terminal(300, 300, (800, 270)), terminal(0, 600, (800, 570))]}, 1.0, 1.0, (0, 30, 0, 30))
        self.assertEqual((panes["a"]["terminal"][3], panes["b"]["terminal"][3], loose), (570, 270, 0))
        self.assertEqual((panes["a"]["layer"], panes["b"]["layer"]), (True, False))

    def test_two_panes_with_one_corner_are_told_apart_by_the_size(self):
        # A zoom of the upper of two stacked panes: `a` is the whole area now and lies over `b`, which stays until the
        # motion ends. Both want rects end at y 600, so each terminal's bottom-left corner is a corner of both panes.
        # Each terminal has its own pane's size: no frame of a wrong size, whatever the order of the rows.
        for rows in ([terminal(0, 600, (800, 570)), terminal(300, 300, (800, 270))], [terminal(300, 300, (800, 270)), terminal(0, 600, (800, 570))]):
            panes, _, loose = TOOL.frame_state({"panes": [pane("b", 300, 300), pane("a", 0, 600)], "terminal": rows}, 1.0, 1.0, (0, 30, 0, 30))
            self.assertEqual((panes["a"]["terminal"][3], panes["b"]["terminal"][3], loose), (570, 270, 0))
            self.assertEqual((panes["a"]["mismatch"], panes["b"]["mismatch"]), (False, False))
        # The zoomed pane's terminal still at its old size, at the pane's top: it is `a`'s, and a wrong size.
        panes, _, _ = TOOL.frame_state({"panes": [pane("b", 300, 300), pane("a", 0, 600)],
                                        "terminal": [terminal(300, 300, (800, 270)), terminal(0, 300, (800, 270))]}, 1.0, 1.0, (0, 30, 0, 30))
        self.assertEqual((panes["a"]["terminal"][1], panes["a"]["layer"], panes["b"]["layer"]), (30, True, False))

    def test_a_kept_picture_off_its_panes_top_left_corner_is_a_wrong_place(self):
        # A zoom of the upper of two stacked panes whose terminal keeps its old size for its program's repaint: `a` is
        # the whole area and lies over `b`. Kept on the top edge of its area the old picture is where it stood: a wrong
        # size, no wrong place. Kept on the bottom edge it is a wrong place too (the take of 2026-12-08: the pane's
        # upper half showed no text for the 13 frames of the keep, and the count of empty panes was 0). `b`'s own
        # terminal is right in both.
        for y, off in ((0, False), (300, True)):
            kept = terminal(y, 300, (800, 270), "request")
            panes, _, loose = TOOL.frame_state({"panes": [pane("b", 300, 300), pane("a", 0, 600)],
                                                "terminal": [terminal(300, 300, (800, 270)), kept]}, 1.0, 1.0, (0, 30, 0, 30))
            self.assertEqual((panes["a"]["terminal"] is kept, panes["a"]["layer"], panes["a"]["off_top"], panes["b"]["off_top"], loose),
                             (True, True, off, False, 0))
        # In an act's row: a split whose old terminal keeps its old size at its pane's top for 4 frames has none; the
        # same 4 frames 4 points lower are 4.
        made = trace(4, 0, layer=True)
        self.assertEqual(TOOL.analyze(made, take())["acts"][0]["kept_off_top_frames"], 0)
        for sample in made["samples"][21:25]:
            sample["terminal"][0][1] += 4
        report = TOOL.analyze(made, take())
        self.assertEqual((report["acts"][0]["kept_off_top_frames"], TOOL.totals_of(report["acts"])["kept_off_top_frames"]), (4, 4))
        # Rows of a take of before this count have none: the total says so, never 0.
        self.assertEqual(TOOL.totals_of([{key: value for key, value in report["acts"][0].items() if key != "kept_off_top_frames"}])["kept_off_top_frames"], NM)

    def test_the_new_pane_of_a_split_is_empty_until_its_terminal_has_a_picture(self):
        # The pane `b` shows from frame 21; its terminal's first picture is 2 frames later; its first ink 5 frames
        # after the motion's end (frame 21 and 100 ms: frame 27).
        ink = lambda index, name: (500 if name == "b" and index >= 32 else 0, 10000)  # noqa: E731
        report = TOOL.analyze(trace(3, 2), take(100.0), ink)
        row = report["acts"][0]
        self.assertEqual((row["new_pane"], row["new_pane_empty_frames"], row["new_pane_first_ink_frames"], row["new_pane_ink_at_motion_end"]), ("b", 2, 11, False))
        self.assertAlmostEqual(row["new_pane_empty_ms"], 2 * FRAME, delta=0.1)
        found = TOOL.totals_of(report["acts"])["new_pane_empty"]
        self.assertEqual((found["splits"], found["frames"], found["not_measured"]), (1, {"n": 1, "p50": 2, "max": 2}, 0))
        self.assertTrue(report["stats"]["terminals_grew"])

    def test_a_new_pane_with_no_terminal_row_is_not_measured(self):
        made = trace(0, 0)
        for sample in made["samples"]:
            del sample["terminal"][1:]  # an app without `rescan`: the trace has the first terminal only
        report = TOOL.analyze(made, take())
        self.assertIn(TOOL.NOT_MEASURED, report["acts"][0]["new_pane_empty"])
        self.assertEqual((TOOL.totals_of(report["acts"])["new_pane_empty"]["not_measured"], report["stats"]["terminals_grew"]), (1, False))

    def test_a_pause_of_the_output_and_its_counters(self):
        # The first terminal's output is paused from the change's frame (21) for 6 frames: to the motion's end, 100 ms.
        made = trace(0, 0)
        for index, sample in enumerate(made["samples"]):
            sample["terminal"][0] += [1 if 21 <= index < 27 else 0, 1 if index >= 21 else 0, 0, 0, 0]
            for row in sample["terminal"][1:]:
                row += [0, 0, 0, 0, 0]
        report = TOOL.analyze(made, take(100.0))
        row = report["acts"][0]
        self.assertEqual((row["paused_terminals"], row["paused_frames_max"], row["pauses_not_ended_with_the_motion"]), (1, 6, 0))
        self.assertAlmostEqual(row["pause_ms_max"], 6 * FRAME, delta=0.1)
        self.assertTrue(row["pauses"][0]["ended_within_one_frame_of_the_motion_end"])
        self.assertEqual(report["stats"]["pause_counters"], {"begun": 1, "ended_at_limit": 0, "ended_by_key": 0, "refused": 0})
        # The same pause with a motion of 40 ms: it ended 60 ms after the motion.
        late = TOOL.analyze(made, take(40.0))["acts"][0]
        self.assertEqual((late["pauses_not_ended_with_the_motion"], late["pauses"][0]["ended_within_one_frame_of_the_motion_end"]), (1, False))
        # Rows that end at `host frame` (an app without the pause): no pause fields at all.
        plain = TOOL.analyze(trace(0, 0), take(100.0))
        self.assertNotIn("pauses", plain["acts"][0])
        self.assertFalse(plain["stats"]["pause_columns"])

    def test_a_stall_of_the_main_thread_in_an_act(self):
        made = take(100.0)
        made["stalls"] = [{"start_s": 100.0 + 21 * FRAME / 1000, "duration_ms": 70.0}, {"start_s": 99.0, "duration_ms": 60.0}]
        row = TOOL.analyze(trace(0, 0), made)["acts"][0]
        self.assertEqual((row["main_stalls"], row["main_stall_max_ms"], row["main_stall_frames"]), (1, 70.0, 4))
        self.assertNotIn("main_stalls", TOOL.analyze(trace(0, 0), take())["acts"][0])

    def test_a_create_is_no_pane_act(self):
        # create-split: the maker keys before the split change no pane, so only the split has a row.
        made = take()
        made["acts"][:0] = [{"kind": "create", "label": f"create {n + 1}", "chord": "ctrl+`", "sent_s": 100.0 + (10 + n) * FRAME / 1000} for n in range(3)]
        report = TOOL.analyze(trace(0, 0), made)
        self.assertEqual((report["failures"], [row["label"] for row in report["acts"]]), ([], ["split 1"]))
        self.assertEqual(TOOL.case_of({"scenario": "create-split", "program": "shell", "runs": []})[1], "shell")

    def test_a_typed_key_is_no_pane_act(self):
        made = take()
        made["acts"].append({"kind": "type", "label": "type in zoom", "where": "zoom", "sent_s": made["acts"][0]["sent_s"] + 0.06})
        report = TOOL.analyze(trace(0, 0), made)
        self.assertEqual((len(report["acts"]), report["failures"]), (1, []))

    def test_the_longest_gap_between_changes(self):
        self.assertAlmostEqual(TOOL.longest_gap([0.9, 1.1, 1.2, 1.7, 2.3], 1.0, 2.0), 0.6)  # 1.7 to the first change after 2.0
        self.assertAlmostEqual(TOOL.longest_gap([], 1.0, 2.0), 1.0)
        self.assertEqual(TOOL.spread([3, None, 1, 2]), {"n": 3, "p50": 2, "max": 3})

    def test_a_terminal_row_of_15_16_17_and_20_values(self):
        state = lambda values: TOOL.frame_state({"panes": [pane("a", 0, 600)], "terminal": [terminal(0, 600, (800, 570)) + values]},  # noqa: E731
                                                1.0, 1.0, (0, 30, 0, 30))[0]["a"]
        read = [(found["covered"], found["waits"], found["paused"], found["pause_counters"])
                for found in map(state, ([], [1], [0], [1, 3], [1, 2, 0, 1, 0]))]
        self.assertEqual(read, [(None, None, False, None), (True, None, False, None), (False, None, False, None), (True, 3, False, None),
                                (None, None, True, [2, 0, 1, 0])])
        # 15 values: covered and the wait are NOT MEASURED, and the wrong pictures are the size mismatches alone, with a note.
        old = TOOL.analyze(trace(3, 0), take())
        row = old["acts"][0]
        self.assertEqual((row["covered_frames"], row["wrong_picture_frames"], row["size_mismatch_frames"]), (NM, 3, 3))
        self.assertIn(NM, row["wrong_picture_note"])
        self.assertEqual((row["wait_taken"], row["wait_ticks"], TOOL.totals_of(old["acts"])["wait_taken"]), (NM, NM, NM))
        self.assertEqual((old["stats"]["covered_columns"], old["stats"]["rest_covered_frames"], old["stats"]["wait_columns"]), (False, NM, False))
        # 16 values: the 16th is `covered` (the frames 23 to 27), and a 1 there is no paused output. That app has no wait.
        new = TOOL.analyze(new_app(0), take(100.0))
        row = new["acts"][0]
        self.assertEqual((row["covered_frames"], row["wrong_picture_frames"], row["size_mismatch_frames"], row["lag_frames"]), (5, 5, 0, 0))
        self.assertNotIn("pauses", row)
        self.assertNotIn("wrong_picture_note", row)
        self.assertEqual((row["wait_taken"], row["wait_ticks"], TOOL.totals_of(new["acts"])["wait_taken"]), (NO, NO, NO))
        self.assertEqual((new["stats"]["covered_columns"], new["stats"]["pause_columns"], new["stats"]["rest_covered_frames"]), (True, False, 0))
        # 20 values: the pause is read, and covered and the wait are NOT MEASURED (the 16th value is `output paused`).
        paused = TOOL.analyze(more(trace(0, 0), lambda index, at: [1 if at == 0 and 21 <= index < 27 else 0, 0, 0, 0, 0]), take(100.0))
        row = paused["acts"][0]
        self.assertEqual((row["paused_terminals"], row["paused_frames_max"], row["covered_frames"], row["wrong_picture_frames"]), (1, 6, NM, 0))
        self.assertEqual((row["wait_taken"], paused["stats"]["pause_columns"], paused["stats"]["covered_columns"]), (NM, True, False))

    def test_an_act_that_took_a_wait_and_one_that_did_not(self):
        # Rows of 17 values: the split raises `commit waits` of the first terminal by 1, and its new terminal has 2
        # (a terminal that the act made counts from 0); the close raises none.
        frames, acts = fixed_app()
        report = TOOL.analyze(frames, {"acts": acts, "scale": 1})
        self.assertEqual(report["failures"], [])
        split, close = report["acts"]
        self.assertEqual((split["wait_taken"], split["wait_ticks"], close["wait_taken"], close["wait_ticks"]), (True, 3, False, 0))
        # `covered` is the 16th value of a row of 17 too, and such a row has no pause.
        self.assertEqual((split["covered_frames"], report["stats"]["covered_columns"], report["stats"]["wait_columns"], report["stats"]["pause_columns"]),
                         (0, True, True, False))
        totals = TOOL.totals_of(report["acts"])
        self.assertEqual(totals["wait_taken"], {"split": {"wait_taken_acts": 1, "acts": 1, "wait_ticks": 3}, "close": {"wait_taken_acts": 0, "acts": 1, "wait_ticks": 0}})
        self.assertEqual((TOOL.waits_words(totals["wait_taken"]), TOOL.waits_words(NO)), ("split 1/1, close 0/1", "NOT IN THIS APP"))
        # Rows of 17 values have no `ahead of grid`: NOT MEASURED in each act, in the totals and in the line.
        self.assertEqual((split["ahead_of_grid_presents"], split["ahead_of_grid_longest_ms"], totals["ahead_of_grid"], report["stats"]["ahead_columns"]),
                         (NM, NM, NM, False))
        self.assertEqual(TOOL.ahead_words(totals["ahead_of_grid"], 16.7), NM)

    def test_a_size_that_showed_before_its_pty_had_the_grid(self):
        # Rows of 19 values: `covered` and `commit waits` as in a row of 17, then each terminal's presents of a size
        # whose own grid still waited and the longest such time, both cumulative. The split's window raises the first
        # terminal's count from 1 to 3 (and its longest time to 9.5 ms); the close's raises nothing.
        frames, acts = fixed_app()
        frames = more(frames, lambda index, at: ([3, 9.5] if index >= 21 else [1, 2.0]) if at == 0 else [0, 0.0])
        report = TOOL.analyze(frames, {"acts": acts, "scale": 1})
        self.assertEqual(report["failures"], [])
        split, close = report["acts"]
        self.assertEqual((split["ahead_of_grid_presents"], split["ahead_of_grid_longest_ms"], close["ahead_of_grid_presents"], close["ahead_of_grid_longest_ms"]),
                         (2, 9.5, 0, 9.5))
        # A row of 19 values keeps `covered` and `commit waits` where a row of 17 has them.
        self.assertEqual((split["wait_taken"], split["wait_ticks"], split["covered_frames"], report["stats"]["ahead_columns"]), (True, 3, 0, True))
        totals = TOOL.totals_of(report["acts"])
        self.assertEqual(totals["ahead_of_grid"], {"presents": 2, "longest_ms": 9.5})
        self.assertEqual(TOOL.ahead_words(totals["ahead_of_grid"], 16.7), "2 presents, longest 9.5 ms")
        self.assertEqual(TOOL.ahead_words({"presents": 2, "longest_ms": 25.0}, 16.7), "2 presents, longest 25.0 ms FLAG: over one refresh of 16.7 ms")
        # A terminal whose pane was there before the key with no row of its own has no count to start from.
        for sample in frames["samples"][:21]:
            sample["terminal"] = []
        self.assertEqual(TOOL.analyze(frames, {"acts": acts[:1], "scale": 1})["acts"][0]["wait_ticks"], 2)

    def test_wrong_picture_frames_are_the_size_mismatches_and_the_covered_frames_each_once(self):
        # A size mismatch in the frames 21 to 23, covered in 23 to 27: 7 frames, the frame 23 once.
        report = TOOL.analyze(new_app(3), take())
        row = report["acts"][0]
        self.assertEqual((row["size_mismatch_frames"], row["covered_frames"], row["wrong_picture_frames"]), (3, 5, 7))
        # A covered frame is no lag, and the settled frame is where it was.
        self.assertEqual(row["lag_frames"], 3)
        self.assertAlmostEqual(row["key_to_settled_ms"], 5.5 * FRAME, delta=0.1)
        totals = TOOL.totals_of(report["acts"])
        self.assertEqual((totals["size_mismatch_frames"], totals["covered_frames"], totals["wrong_picture_frames"]), (3, 5, 7))
        self.assertNotIn("wrong_picture_note", totals)
        # With rows of an app without `covered`: no covered count, and those rows' size mismatches (2) with the 7.
        both = TOOL.totals_of(report["acts"] + TOOL.analyze(trace(2, 0), take())["acts"])
        self.assertEqual((both["covered_frames"], both["wrong_picture_frames"]), (NM, 9))
        self.assertIn(NM, both["wrong_picture_note"])

    def test_the_main_time_of_each_frame(self):
        report = TOOL.analyze(new_app(3), take())
        row = report["acts"][0]
        # The key is at frame 19.5 and the settled frame is 24: the frames 19 to 24 (1, 1, 9, 9, 9 and 2 ms).
        self.assertEqual(row["main_ms_per_frame"], {"p50": 2.0, "p95": 9.0, "max": 9.0, "frames": 6})
        self.assertEqual(row["main_ms_per_frame_values"], [1.0, 1.0, 9.0, 9.0, 9.0, 2.0])
        # At rest: the frames 1 to 18 and 25 to 59 (the first sample has no `busy`), one of them of 5 ms.
        self.assertEqual(report["stats"]["main_ms_per_frame_rest"], {"p50": 1.0, "p95": 1.0, "max": 5.0, "frames": 53})
        totals = TOOL.totals_of(report["acts"], report["stats"]["main_ms_per_frame_rest_values"])
        self.assertEqual((totals["main_ms_per_frame"], totals["main_ms_per_frame_rest"]), (row["main_ms_per_frame"], report["stats"]["main_ms_per_frame_rest"]))
        # A trace with no `busy`: NOT MEASURED in the act, at rest and in the totals, and no list of values.
        old = TOOL.analyze(trace(3, 0), take())
        self.assertEqual((old["acts"][0]["main_ms_per_frame"], old["stats"]["main_ms_per_frame_rest"]), (NM, NM))
        self.assertNotIn("main_ms_per_frame_values", old["acts"][0])
        totals = TOOL.totals_of(old["acts"])
        self.assertEqual((totals["main_ms_per_frame"], totals["main_ms_per_frame_rest"]), (NM, NM))
        self.assertEqual(TOOL.frame_spread(range(1, 21)), {"p50": 10, "p95": 19, "max": 20, "frames": 20})

    def test_the_report_of_a_run_has_covered_and_the_main_time(self):
        with tempfile.TemporaryDirectory() as folder:
            report = run_of(folder, "column-shell", [(new_app(3), take()["acts"]), closing(new=True)])
            self.assertEqual(report["failures"], [])
            totals = report["totals"]
            self.assertEqual((totals["acts_measured"], totals["covered_frames"], totals["wrong_picture_frames"]), (2, 5, 7))
            # The split's 6 frames and the close's 3 (37 to 39); at rest the other frames of the 2 traces: 53 and 56.
            self.assertEqual((totals["main_ms_per_frame"]["frames"], totals["main_ms_per_frame_rest"]["frames"]), (9, 109))
            self.assertEqual(report["main_ms_per_frame_rest"], {"p50": 1.0, "p95": 1.0, "max": 5.0, "frames": 109})
            self.assertTrue(report["covered_check"].startswith("measured"))
            self.assertTrue(report["wait_check"].startswith(NO))
            self.assertIn("16 or 17 values has no pause", report["pauses"])
            self.assertIn(f"covered_frames 5, wrong_picture_frames 7, wait taken {NO},", TOOL.summary(report, 1))
            self.assertIn("main ms per frame in the acts p50 1.0 p95 9.0 max 9.0, at rest p50 1.0 p95 1.0 max 5.0", TOOL.summary(report, 1))
            self.assertIn("p50 2.0 p95 9.0 max 9.0", TOOL.table(report))
            # The totals of each run together, from the report as its file has it (--analyze reads the other runs so).
            both = TOOL.all_totals([report, json.loads(json.dumps(report))])
            self.assertEqual((both["runs"], both["covered_frames"], both["main_ms_per_frame"]["frames"], both["main_ms_per_frame_rest"]["frames"]), (2, 10, 18, 218))
            # A run of an older app: NOT MEASURED, in words, in each place.
            old = run_of(folder, "old", [(trace(3, 0), take()["acts"])])
            self.assertEqual((old["main_ms_per_frame_rest"], old["totals"]["covered_frames"], old["totals"]["wrong_picture_frames"]), (NM, NM, 3))
            self.assertTrue(old["covered_check"].startswith(NM))
            self.assertTrue(old["wait_check"].startswith(NM))
            self.assertIn(f"covered_frames {NM}, wrong_picture_frames 3, wait taken {NM},", TOOL.summary(old, 1))
            self.assertIn(f"main ms per frame in the acts {NM}, at rest {NM}", TOOL.summary(old, 1))
            # A run of the fixed app: the acts that took a wait, of the acts of each type.
            fixed = run_of(folder, "fixed", [fixed_app()])
            self.assertEqual(fixed["failures"], [])
            self.assertTrue(fixed["wait_check"].startswith("measured"))
            self.assertIn("wait taken split 1/1, close 0/1,", TOOL.summary(fixed, 1))
            self.assertEqual(TOOL.all_totals([fixed, json.loads(json.dumps(fixed))])["wait_taken"]["split"], {"wait_taken_acts": 2, "acts": 2, "wait_ticks": 6})

    def test_a_take_with_reduce_motion_asked_is_judged_and_one_without_fails(self):
        with tempfile.TemporaryDirectory() as folder:
            still = {"reduce_motion": True, "animations_enabled": True, "pane_animations": True, "disabled_categories": []}
            asked = run_of(folder, "asked", [(trace(0, 0), take()["acts"])], motion=still, reduce_motion_asked=True)
            found = run_of(folder, "found", [(trace(0, 0), take()["acts"])], motion=still)
        self.assertEqual((asked["failures"], asked["reduce_motion_asked"], asked["totals"]["size_mismatch_frames"]), ([], True, 0))
        self.assertIn("animates no pane motion", found["failures"][0])

    def test_the_host_beside_a_take(self):
        with tempfile.TemporaryDirectory() as folder:
            # No build process in a sample: the run is clean. (The fixed app's split key is at 100.325 s, its close key at 101.625 s.)
            clean = run_of(folder, "clean", [fixed_app()], host=host_of((100.0, ["Finder", "cmux", "ps"]), (103.0, ["Finder"])))
            self.assertEqual({key: clean["host"][key] for key in ("load_before", "load_after", "load_max", "samples", "build_samples", "builds", "first_build_at_s")},
                             {"load_before": [1.0, 1.0, 0.5], "load_after": [2.0, 1.2, 0.6], "load_max": 2.0, "samples": 2, "build_samples": 0, "builds": {},
                              "first_build_at_s": None})
            self.assertEqual((clean["void_for_timings"], [row["build_beside"] for row in clean["acts"]], TOOL.host_state(clean)), (False, [False, False], "clean"))
            self.assertIn("host: no build beside it in 2 samples, max load 2.0", TOOL.summary(clean, 1))
            self.assertNotIn("VOID", TOOL.summary(clean, 1))
            # A build in the last sample before the close key, and none near the split: the close alone has it beside
            # it, and the run is void for timings. It does not fail.
            void = run_of(folder, "void", [fixed_app()], host=host_of((100.0, ["Finder"]), (101.5, ["cargo", " cargo", "rustc", "Finder"]), (104.5, ["Finder"]), load=9.5))
            self.assertEqual((void["failures"], void["void_for_timings"], [row["build_beside"] for row in void["acts"]]), ([], True, [False, True]))
            self.assertEqual({key: void["host"][key] for key in ("samples", "build_samples", "builds", "first_build_at_s", "last_build_at_s", "load_max", "build_beside_acts")},
                             {"samples": 3, "build_samples": 1, "builds": {"cargo": 2, "rustc": 1}, "first_build_at_s": 1.6, "last_build_at_s": 1.6, "load_max": 9.5,
                              "build_beside_acts": ["close 1"]})
            self.assertIn("VOID FOR TIMINGS: a build ran beside it (cargo x2, rustc x1; max load 9.5)", TOOL.summary(void, 1))
            both = TOOL.all_totals([clean, void])
            self.assertEqual((both["runs_void_for_timings"], both["host"]["clean"], both["host"]["void"], both["host"]["load_max"]), ([1], 1, 1, 9.5))
            # A take of before the record: said so, and no act says that it had a build beside it or not.
            old = run_of(folder, "old", [fixed_app()])
            self.assertTrue(old["host"].startswith(TOOL.HOST_NOT_RECORDED))
            self.assertEqual(("void_for_timings" in old, "build_beside" in old["acts"][0], TOOL.host_state(old)), (False, False, "not recorded"))
            self.assertIn(f", {TOOL.HOST_NOT_RECORDED}, trace mode", TOOL.summary(old, 1))
        # A sample in the time, or the nearest one before it.
        samples = [{"t_s": 1.0, "builds": {}}, {"t_s": 2.0, "builds": {"cargo": 1}}, {"t_s": 9.0, "builds": {}}]
        self.assertEqual([TOOL.build_beside(samples, lo, hi) for lo, hi in ((1.5, 2.5), (2.5, 3.0), (9.5, 10.0), (0.1, 0.5))], [True, True, False, False])

    def test_the_watch_of_the_host_stops_with_the_take(self):
        calls, third = [], threading.Event()

        def names():
            calls.append(1)
            if len(calls) >= 3:
                third.set()
            return ["swift-frontend", "swift-frontend", " cargo ", "Finder"]

        with mock.patch.object(TOOL, "process_names", names):
            watch = TOOL.HostWatch(0.05).start()
            self.assertTrue(third.wait(10))  # the sample of the start, and 2 of the thread
            samples = watch.stop()
        self.assertFalse(watch.thread.is_alive())
        self.assertGreaterEqual(len(samples), 3)
        self.assertEqual((samples[0]["builds"], sorted(samples[0])), ({"swift-frontend": 2, "cargo": 1}, ["builds", "load", "t_s"]))
        # Processes that were not listed: an error in the sample, and a report whose builds are NOT MEASURED, not 0.
        with mock.patch.object(TOOL, "process_names", side_effect=OSError("no ps")):
            failed = TOOL.host_sample()
        self.assertEqual(("builds" in failed, failed["error"]), (False, "no ps"))
        report = TOOL.host_report({"started_s": 1.0, "samples": [failed]}, [])
        self.assertEqual((report["build_samples"], report["builds"], TOOL.host_state({"host": report})), (NM, NM, "not recorded"))


class Compare(unittest.TestCase):
    def folders(self, root):
        """`before`: 2 runs of an older app, each in a report file of its own in a subfolder (rows of 15 values, no
        `busy`, no record of the host): the old terminal waits 1 frame in one and 5 in the other. `after`: one run of
        an app with the newer trace and without the fix (16 values), and an eraser of 200 ms, which `before` does not
        have. `fixed`: one run of the fixed app (17 values). The runs of `after` and `fixed` had no build beside them."""
        before, after, fixed = (os.path.join(root, name) for name in ("before", "after", "fixed"))
        quiet = lambda: host_of((100.0, ["Finder", "cmux"]))  # noqa: E731
        for index, (late, reply) in enumerate(((1, 80.0), (5, 120.0))):
            folder = os.path.join(before, f"take-{index + 1}")
            report_of(folder, "column-shell", [run_of(folder, "column-shell", [(trace(late, 0), keyed(reply)), closing()])])
        report_of(after, "column-shell", [run_of(after, "column-shell", [(new_app(3), keyed(30.0)), closing(new=True)], host=quiet())])
        report_of(after, "column-eraser-200ms", [run_of(after, "column-eraser-200ms", [(new_app(0), take()["acts"])], program="eraser", repaint_ms=200.0,
                                                        host=quiet())], repaint_ms=200.0)
        report_of(fixed, "column-shell", [run_of(fixed, "column-shell", [fixed_app()], host=quiet())])
        return before, after, fixed

    def test_the_cases_of_two_labels(self):
        with tempfile.TemporaryDirectory() as root:
            before, after, fixed = self.folders(root)
            document = TOOL.compare([("before", before), ("after", after)])
            waits = {row["case"]: row["cells"] for row in TOOL.compare([("before", before), ("after", after), ("fixed", fixed)])["tables"][0]["rows"]}
        # The acts that took a wait, of the acts of the row: of the fixed app alone.
        self.assertEqual([waits["shell splits"][label]["wait_taken"] for label in ("before", "after", "fixed")],
                         [NM, NO, {"wait_taken_acts": 1, "acts": 1, "wait_ticks": 3}])
        self.assertEqual([TOOL.cell_words("wait_taken", waits[case]["fixed"]) for case in ("shell splits", "shell closes", "eraser 200 ms splits")], ["1/1", "0/1", NM])
        self.assertEqual((document["labels"], [part["scenario"] for part in document["tables"]]), (["before", "after"], ["column"]))
        self.assertEqual(document["folders"]["before"]["reports"], [os.path.join("take-1", "column-shell.json"), os.path.join("take-2", "column-shell.json")])
        rows = {row["case"]: row["cells"] for row in document["tables"][0]["rows"]}
        self.assertEqual(list(rows), ["shell splits", "shell closes", "eraser 200 ms splits"])
        # The 2 runs of `before` are pooled: the acts are summed, and the percentiles are of the 2 splits.
        old, new = rows["shell splits"]["before"], rows["shell splits"]["after"]
        self.assertEqual((old["runs"], old["acts"], old["size_mismatch_frames"], old["lag_frames"]), (2, 2, 6, {"n": 2, "p50": 1, "max": 5}))
        self.assertEqual((old["covered_frames"], old["wrong_picture_frames"], old["covered_not_measured"]), (NM, 6, True))
        self.assertEqual((old["main_ms_per_frame"], old["main_stalls"], old["blank_frames"], old["new_pane_first_ink_ms"]), (NM, NM, NM, NM))
        self.assertEqual(old["new_pane_empty_ms"], {"n": 2, "p50": 0.0, "max": 0.0})
        # For each act: the mean and the max of the wrong-size frames, beside their total; the keys' own turns.
        self.assertEqual((old["size_mismatch_frames_per_act"], old["blank_frames_per_act"]), ({"mean": 3.0, "max": 5, "n": 2}, NM))
        self.assertEqual((old["own_turn_ms"], new["own_turn_ms"]), ({"p50": 80.0, "p95": 120.0, "max": 120.0, "n": 2}, {"p50": 30.0, "p95": 30.0, "max": 30.0, "n": 1}))
        self.assertNotIn("covered_frames_per_unzoom", old)
        self.assertEqual((new["runs"], new["acts"], new["size_mismatch_frames"], new["covered_frames"], new["wrong_picture_frames"]), (1, 1, 3, 5, 7))
        self.assertNotIn("covered_not_measured", new)
        self.assertEqual(new["main_ms_per_frame"], {"p50": 2.0, "p95": 9.0, "max": 9.0, "frames": 6})
        # The closes are rows of their own, and a close makes no pane.
        closes = rows["shell closes"]
        self.assertEqual((closes["before"]["acts"], closes["before"]["new_pane_empty_ms"], closes["after"]["covered_frames"]), (2, "n/a", 0))
        self.assertEqual(closes["after"]["main_ms_per_frame"], {"p50": 1.0, "p95": 1.0, "max": 1.0, "frames": 3})
        # A case that a label has no report of: each of its cells is NOT MEASURED.
        self.assertEqual(set(rows["eraser 200 ms splits"]["before"].values()), {NM})
        self.assertEqual(rows["eraser 200 ms splits"]["after"]["covered_frames"], 5)
        # The reports of `before` have no `host`: its timings are not trusted as clean, and its counts have no mark.
        self.assertEqual((old["timings"], new["timings"], old["runs_host_not_recorded"], "under_load_runs" in old), (TOOL.HOST_NOT_RECORDED, "clean", 2, False))
        self.assertEqual([TOOL.cell_words(key, old) for key in ("runs", "lag_frames", "key_to_change_ms", "size_mismatch_frames", "dropped_frames")],
                         [f"2 ({TOOL.HOST_NOT_RECORDED})", f"1 / 5 ({TOOL.HOST_NOT_RECORDED})", f"41.7 / 41.7 ({TOOL.HOST_NOT_RECORDED})", "6", "0"])
        self.assertEqual(document["hosts"], {"before": {"runs": 2, "clean": 0, "void": 0, "host_not_recorded": 2, "load_max": TOOL.HOST_NOT_RECORDED, "builds": {}},
                                             "after": {"runs": 2, "clean": 2, "void": 0, "host_not_recorded": 0, "load_max": 2.0, "builds": {}}})

    def test_a_run_with_a_build_beside_it_and_a_clean_run_of_the_same_case(self):
        with tempfile.TemporaryDirectory() as root:
            loaded = os.path.join(root, "loaded")
            # A build process in a sample between the split's key (100.325 s) and its settled frame, with a load of 9.5.
            built = lambda: host_of((100.0, ["Finder"]), (100.33, ["cargo", "Finder"]), load=9.5)  # noqa: E731
            # The shell: a clean run (the old terminal waits 3 frames, the key's call took 30 ms) and a run with the
            # build beside it (1 frame, 500 ms). The eraser: the run with the build alone.
            report_of(loaded, "column-shell", [run_of(loaded, "column-shell", [(new_app(3), keyed(30.0))], host=host_of((100.0, ["Finder"]))),
                                               run_of(loaded, "column-shell-2", [(new_app(1), keyed(500.0))], run=2, host=built())])
            report_of(loaded, "column-eraser-200ms", [run_of(loaded, "column-eraser-200ms", [(new_app(0), keyed(700.0))], program="eraser", repaint_ms=200.0,
                                                             host=built())], repaint_ms=200.0)
            document = TOOL.compare([("loaded", loaded)])
        self.assertEqual(document["hosts"]["loaded"], {"runs": 3, "clean": 1, "void": 2, "host_not_recorded": 0, "load_max": 9.5, "builds": {"cargo": 1}})
        rows = {row["case"]: row["cells"]["loaded"] for row in document["tables"][0]["rows"]}
        shell, eraser = rows["shell splits"], rows["eraser 200 ms splits"]
        # The timings are of the clean run alone; the counts are of both, and say that one of them was under load.
        self.assertEqual((shell["timings"], shell["under_load_runs"], shell["counted_runs"], shell["lag_frames"], shell["size_mismatch_frames"], shell["covered_frames"]),
                         ("clean", 1, 2, {"n": 1, "p50": 3, "max": 3}, 4, 10))
        self.assertEqual([TOOL.cell_words(key, shell) for key in ("runs", "acts", "lag_frames", "own_turn_ms", "main_ms_per_frame", "size_mismatch_frames",
                                                                  "size_mismatch_frames_per_act", "wrong_picture_frames")],
                         ["2 (1 void)", "2", "3 / 3", "30.0 / 30.0 / 30.0", "2.0 / 9.0 / 9.0", "4 (1 of 2 runs under load)", "2.0 / 3 (1 of 2 runs under load)",
                          "13 (1 of 2 runs under load)"])
        # No clean run of the case is left: each timing cell says so, and the counts are kept and marked.
        self.assertEqual(eraser["timings"], TOOL.VOID)
        self.assertEqual({key: eraser[key] for key in TOOL.TIMINGS if key in eraser}, dict.fromkeys([key for key in TOOL.TIMINGS if key in eraser], TOOL.VOID))
        self.assertEqual([TOOL.cell_words(key, eraser) for key in ("runs", "lag_frames", "own_turn_ms", "key_to_final_ms", "wait_taken", "new_pane_empty_ms",
                                                                   "covered_frames", "size_mismatch_frames", "dropped_frames")],
                         ["1 (1 void)", TOOL.VOID, TOOL.VOID, TOOL.VOID, TOOL.VOID, TOOL.VOID, "5 (under load)", "0 (under load)", "0 (under load)"])
        lines = TOOL.compare_words(document).splitlines()
        self.assertEqual(lines[:2], ["- loaded: 3 runs, 1 clean, 2 void (build beside: cargo x1), max load 9.5", ""])
        self.assertTrue([line for line in lines if line.startswith(f"{TOOL.VOID}: ")] and [line for line in lines if line.startswith(f"{TOOL.UNDER_LOAD}: ")])
        self.assertFalse([line for line in lines if line.startswith(f"{TOOL.HOST_NOT_RECORDED}: ")])

    def test_the_rows_of_zooms_and_unzooms(self):
        act = lambda label, taken, covered: {"label": label, "frames": 30, "size_mismatch_frames": 0, "covered_frames": covered,  # noqa: E731
                                             "wrong_picture_frames": covered, "wait_taken": taken, "wait_ticks": int(taken) * 2, "reply_ms": 20.0}
        runs = [{"acts": [act("zoom 1", True, 0), act("unzoom 1", False, 6), act("zoom 2", False, 0), act("unzoom 2", False, 8)], "host": CLEAN}]
        # zoom: a row for the zooms and one for the unzooms. Only an unzoom has a cover.
        zoom, unzoom = TOOL.compare_cell("zoom", "zoom", runs), TOOL.compare_cell("zoom", "unzoom", runs)
        self.assertEqual([TOOL.cell_words(key, zoom) for key in ("acts", "wait_taken", "covered_frames", "covered_frames_per_unzoom")], ["2", "1/2", "0", "n/a"])
        self.assertEqual([TOOL.cell_words(key, unzoom) for key in ("acts", "wait_taken", "covered_frames", "covered_frames_per_unzoom")], ["2", "0/2", "14", "7.0 / 8"])
        self.assertEqual(unzoom["covered_frames_per_unzoom"], {"mean": 7.0, "max": 8, "n": 2})
        self.assertNotIn("new_pane_empty_ms", zoom)
        # zoom-stream (and zoom-type): one row for the case, with the acts of each type that took a wait.
        both = TOOL.compare_cell("zoom-stream", "", runs)
        self.assertEqual([TOOL.cell_words(key, both) for key in ("acts", "wait_taken", "covered_frames", "covered_frames_per_unzoom", "own_turn_ms")],
                         ["4", "zoom 1/2, unzoom 0/2", "14", "7.0 / 8", "20.0 / 20.0 / 20.0"])
        self.assertEqual([key for key, _ in TOOL.compare_columns("column") if "unzoom" in key], [])

    def test_the_command_prints_and_writes_the_tables(self):
        def command(*words):
            said = io.StringIO()
            with mock.patch.object(sys, "argv", ["terminal-resize-atomic.py", "--compare", *words]), contextlib.redirect_stdout(said), \
                    contextlib.redirect_stderr(io.StringIO()):
                return TOOL.main(), said.getvalue()

        with tempfile.TemporaryDirectory() as root:
            before, after, _ = self.folders(root)
            out, md = os.path.join(root, "compare.json"), os.path.join(root, "compare.md")
            status, said = command(f"after={after}", f"before={before}", "--compare-out", out, "--compare-md", md)
            with open(out) as f:
                document = json.load(f)
            with open(md) as f:
                written = f.read()
            os.makedirs(os.path.join(root, "empty"))
            # Not run: a word that is no LABEL=DIR, a label twice, a folder with no report.
            self.assertEqual([command(before)[0], command(f"a={before}", f"a={after}")[0], command(f"a={os.path.join(root, 'empty')}")[0]], [3, 3, 3])
        self.assertEqual((status, written, document["labels"]), (0, said, ["after", "before"]))
        lines = said.splitlines()
        # First each label's runs by their host, in the order given. The reports of `before` have no `host`.
        self.assertEqual(lines[:3], ["- after: 2 runs, 2 clean, 0 void, max load 2.0",
                                     f"- before: 2 runs, 0 clean, 0 void, 2 {TOOL.HOST_NOT_RECORDED}, max load {NM}", ""])
        # The groups of columns are the labels in the order given: 19 columns each in the table of `column`.
        at = lines.index("### column")
        lines = lines[at:]
        heads = [head.strip() for head in lines[2].strip("|").split("|")]
        self.assertEqual((heads[0], heads[1], heads[20], len(heads)), ("case", "after: runs", "before: runs", 39))
        self.assertEqual(heads[4:10], ["after: wrong-size frames", "after: wrong-size frames per act mean / max", "after: covered frames", "after: wrong-picture frames",
                                       "after: lag frames p50 / max", "after: wait taken (acts)"])
        self.assertEqual(heads[13:16], ["after: own turn ms p50 / p95 / max", "after: key to change ms p50 / max", "after: key to final ms p50 / worst"])
        cells = {line.split("|")[1].strip(): [cell.strip() for cell in line.strip("|").split("|")][1:] for line in lines[4:7]}
        self.assertEqual(list(cells), ["shell splits", "shell closes", "eraser 200 ms splits"])
        splits = cells["shell splits"]
        # after: runs, acts, wrong-size (and for each act), covered, wrong-picture, lag, wait taken, own turn, main ms per frame.
        self.assertEqual(splits[0:2] + splits[3:9] + [splits[12], splits[15]],
                         ["1", "1", "3", "3.0 / 3", "5", "7", "3 / 3", NO, "30.0 / 30.0 / 30.0", "2.0 / 9.0 / 9.0"])
        # before: 2 runs pooled, and no value of the newer trace. Its timings say that the host was not recorded; its counts do not.
        absent = f"({TOOL.HOST_NOT_RECORDED})"
        self.assertEqual(splits[19:21] + splits[22:28] + [splits[31], splits[34]],
                         [f"2 {absent}", "2", "6", "3.0 / 5", NM, f"6 (covered {NM})", f"1 / 5 {absent}", NM, f"80.0 / 120.0 / 120.0 {absent}", NM])
        self.assertEqual((cells["shell closes"][17:19], cells["shell closes"][36:38]), (["n/a", "n/a"], ["n/a", "n/a"]))
        self.assertEqual(cells["eraser 200 ms splits"][19:], [NM] * 19)
        self.assertFalse([cell for row in cells.values() for cell in row if not cell])
        self.assertTrue([line for line in lines if line.startswith("n/a: ")] and [line for line in lines if line.startswith(f"{NO}: ")])
        self.assertTrue([line for line in lines if line.startswith(f"{TOOL.HOST_NOT_RECORDED}: ")])
        self.assertFalse([line for line in lines if line.startswith((f"{TOOL.VOID}: ", f"{TOOL.UNDER_LOAD}: "))])

    def test_the_names_and_the_order_of_the_cases(self):
        case = lambda program, **facts: TOOL.case_of({"scenario": "column", "program": program, "runs": [], **facts})  # noqa: E731
        made = [case("stream"), case("eraser", repaint_ms=200.0), case("eraser"), case("shell", stress={"workspaces": 1500}), case("altscreen", repaint_ms=40),
                case("eraser", repaint_ms=40), case("shell"), case("eraser", runs=[{"repaint_ms": 120.0}]), case("altscreen", repaint_ms=200.0)]
        self.assertEqual([words for _, words, _ in sorted(made, key=lambda found: found[0])],
                         ["shell", "shell stress", "alt screen", "alt screen 200 ms", "eraser 40 ms", "eraser 120 ms", "eraser 200 ms", "eraser", "stream"])
        self.assertEqual(TOOL.case_of({"scenario": "zoom-type", "program": "shell", "runs": [], "stress": {"workspaces": 1500}})[1], "zoom-type stress")
        # key-resize and divider-drag have the program cases, as column and zoom have.
        self.assertEqual([TOOL.case_of({"scenario": scenario, "program": "altscreen", "repaint_ms": ms, "runs": []})[1]
                          for scenario, ms in (("key-resize", 200.0), ("divider-drag", 40))], ["alt screen 200 ms", "alt screen"])
        # A real editor and a real pager are cases of their own, after the fixture's alternate screen; no repaint ms is theirs.
        real = sorted((TOOL.case_of({"scenario": "key-resize", "program": program, "repaint_ms": None, "runs": []}) for program in ("pager", "eraser", "editor", "altscreen")),
                      key=lambda found: found[0])
        self.assertEqual([words for _, words, _ in real], ["alt screen", "editor (vim)", "pager (less)", "eraser"])
        self.assertEqual((sorted(TOOL.REAL_PROGRAMS), all(name in TOOL.PROGRAMS for name in TOOL.REAL_PROGRAMS)), (["editor", "pager"], True))
        self.assertEqual((TOOL.act_kind("key-resize", {"label": "grow 1", "change": 0}), "divider-drag" in TOOL.ZOOMS), ("", False))
        kinds = [TOOL.act_kind("zoom", {"label": "unzoom 2", "change": 0}), TOOL.act_kind("zoom", {"label": "zoom"}), TOOL.act_kind("column", {"change": -1}),
                 TOOL.act_kind("column", {"label": "split 3"}), TOOL.act_kind("column", {"label": "a key"}), TOOL.act_kind("zoom-stream", {"label": "zoom 1"})]
        self.assertEqual(kinds, ["unzoom", "zoom", "close", "split", None, ""])

    def test_a_report_that_keeps_only_its_own_p50_and_max_is_flagged(self):
        self.assertEqual(TOOL.pooled([([3, 1, 2], None), ([4], {"n": 9, "p50": 7, "max": 8})]), {"n": 4, "p50": 2, "max": 4})
        self.assertEqual(TOOL.pooled([([3, 1, 2], None), ([], {"n": 9, "p50": 7, "max": 8})]), {"p50": 2, "max": 8, "n": 12, "pooled_from_run_summaries": True})
        self.assertEqual(TOOL.pooled([([], None), (None, None)]), NM)
        # zoom-type: one run with its typed keys, one with its p50 and max of `zoom` alone.
        runs = [{"host": CLEAN, "acts": [], "typing": {"keys": [{"where": "zoom", "key_to_glyph_ms": 30.0}, {"where": "zoom", "key_to_glyph_ms": 50.0},
                                                                {"where": "rest", "key_to_glyph_ms": 20.0}]}},
                {"host": CLEAN, "acts": [], "typing": {"by_place": {"zoom": {"key_to_glyph_ms": {"n": 5, "p50": 40.0, "max": 90.0}}}}}]
        cell = TOOL.compare_cell("zoom-type", "", runs)
        self.assertEqual(cell["key_to_glyph_ms_zoom"], {"p50": 30.0, "max": 90.0, "n": 7, "pooled_from_run_summaries": True})
        self.assertEqual((cell["key_to_glyph_ms_rest"], cell["key_to_glyph_ms_unzoom"], cell["acts"], cell["runs"]), ({"n": 1, "p50": 20.0, "max": 20.0}, NM, NM, 2))
        self.assertEqual((TOOL.cell_words("key_to_glyph_ms_zoom", cell), TOOL.cell_words("key_to_glyph_ms_unzoom", cell)), ("30.0 / 90.0 *", NM))
        # The typed keys of a run with a build beside it are in no cell; with no other run the cells say so.
        runs[1]["host"] = {"build_samples": 2, "load_max": 12.0, "builds": {"swiftc": 3}}
        cell = TOOL.compare_cell("zoom-type", "", runs)
        self.assertEqual((cell["key_to_glyph_ms_zoom"], cell["timings"], TOOL.cell_words("runs", cell)), ({"n": 2, "p50": 30.0, "max": 50.0}, "clean", "2 (1 void)"))
        alone = TOOL.compare_cell("zoom-type", "", runs[1:])
        self.assertEqual((alone["key_to_glyph_ms_zoom"], alone["timings"], alone["frames"]), (TOOL.VOID, TOOL.VOID, NM))

    def test_a_run_that_failed_and_a_report_of_before_the_new_values(self):
        # A run that failed has its take's acts and no number: the count of its acts, and NOT MEASURED, never 0.
        failed = TOOL.compare_cell("zoom", "zoom", [{"acts": [{"label": "zoom", "sent_s": 1.0}, {"kind": "type", "label": "type in zoom"}], "totals": {},
                                                     "failures": ["the app refused the key"]}])
        self.assertEqual([TOOL.cell_words(key, failed) for key in ("runs", "acts", "frames", "lag_frames", "wrong_picture_frames")],
                         [f"1 (1 failed; {TOOL.HOST_NOT_RECORDED})", "0 of 1", NM, NM, NM])
        # A row of a report of before `covered`, `busy`, the keys' own turns and the record of the host: the size
        # mismatches alone, said so, and timings that are not known to be clean.
        old = TOOL.compare_cell("zoom", "unzoom", [{"acts": [{"label": "unzoom", "frames": 40, "size_mismatch_frames": 4, "lag_frames": 4, "dropped_frames": 0,
                                                              "key_to_change_ms": 30.0, "key_to_final_ms": 130.0, "main_stalls": 0, "main_stall_max_ms": 0}]}])
        absent = f"({TOOL.HOST_NOT_RECORDED})"
        self.assertEqual([TOOL.cell_words(key, old) for key in ("runs", "acts", "covered_frames", "wrong_picture_frames", "main_ms_per_frame", "main_stalls",
                                                                "key_to_final_ms")],
                         [f"1 {absent}", "1", NM, f"4 (covered {NM})", NM, f"0 {absent}", f"130.0 / 130.0 {absent}"])
        self.assertEqual([TOOL.cell_words(key, old) for key in ("own_turn_ms", "wait_taken", "size_mismatch_frames_per_act", "blank_frames_per_act",
                                                                "covered_frames_per_unzoom")], [NM, NM, "4.0 / 4", NM, NM])


if __name__ == "__main__":
    unittest.main()
