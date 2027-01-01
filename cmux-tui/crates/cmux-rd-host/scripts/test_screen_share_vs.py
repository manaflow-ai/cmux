"""Unit tests for screen-share-vs.py: the budget table, compare, the motion frame score and the
Apple (RFB) leg's focus click, click mode and stall handling, and the --app-viewer presented leg,
with fakes (no Mac, no network).

  python3 -m unittest cmux-tui/crates/cmux-rd-host/scripts/test_screen_share_vs.py
"""
import argparse
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import multiprocessing
import os
import re
import shlex
import socket
import sys
import tempfile
import textwrap
import threading
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))


def load_vs():
    loader = importlib.machinery.SourceFileLoader("screen_share_vs", os.path.join(HERE, "screen-share-vs.py"))
    spec = importlib.util.spec_from_loader("screen_share_vs", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


vs = load_vs()


def breakdown_row(**over):
    row = {"up": 1.0, "inject": 0.5, "draw": 10.0, "sck": 6.0, "gate": 2.0, "encode": 5.0,
           "send": 3.0, "first_packet": 1.0, "down": 4.0, "decode": 2.0, "total": 34.0}
    row.update(over)
    return row


def rows_named(b):
    return {r["row"]: r for r in b["rows"]}


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class BudgetTable(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is BudgetTable:
            _ensure_fork_pool()

    @_fork_case("BudgetTable")
    def test_maps_breakdown_onto_design_rows_and_nulls_the_rest(self):
        b = vs.build_budget({"rows": [breakdown_row(), breakdown_row(up=3.0, total=40.0)]},
                            {"g2g": [20.0, 30.0, 40.0]}, label="after", rev="abc")
        rows = rows_named(b)
        self.assertEqual([r["row"] for r in b["rows"]],
                         ["Input", "Screen", " Draw", " Composite", "Capture", " Frame lead", " Gate wait", " Readback", "Encode", "Send", "Network", "Reassembly",
                          "Decode", "Present", "Total"])
        self.assertEqual(rows["Input"]["cmux"]["source"], "up + inject")
        self.assertEqual(sorted([rows["Input"]["cmux"]["p50"], rows["Input"]["cmux"]["p95"]]), [1.5, 3.5])
        self.assertEqual(rows["Capture"]["cmux"]["p50"], 8.0)
        self.assertEqual(rows["Network"]["cmux"]["source"], "down")
        self.assertIn("ledger", rows["Reassembly"]["cmux"]["null"])
        self.assertIn("no window", rows["Present"]["cmux"]["null"])
        self.assertEqual(rows["Total"]["cmux"]["to"], "decoded")
        self.assertEqual(rows["Total"]["apple"]["p50"], 30.0)
        for name in ("Input", "Encode", "Decode", "Present"):
            self.assertIn("null", rows[name]["apple"])
        self.assertIn("headless", rows["Present"]["apple"]["null"])
        self.assertEqual(b["schema"], "cmux.screen-share-budget/1")
        self.assertEqual((b["label"], b["rev"]), ("after", "abc"))

    @_fork_case("BudgetTable")
    def test_sample_with_unknown_part_is_left_out_not_zeroed(self):
        b = vs.build_budget({"rows": [breakdown_row(draw=None), breakdown_row(draw=None)]}, None)
        self.assertIn("null", rows_named(b)["Screen"]["cmux"])
        self.assertEqual(rows_named(b)["Input"]["cmux"]["n"], 2)

    @_fork_case("BudgetTable")
    def test_presented_total_and_derived_present(self):
        b = vs.build_budget({"rows": [breakdown_row()] * 3, "presented": [50.0, 50.0, 50.0]}, None)
        rows = rows_named(b)
        self.assertEqual(rows["Total"]["cmux"]["to"], "presented")
        self.assertEqual(rows["Total"]["cmux"]["p50"], 50.0)
        self.assertEqual(rows["Present"]["cmux"]["p50"], 16.0)
        self.assertTrue(rows["Present"]["cmux"]["derived"])

    @_fork_case("BudgetTable")
    def test_ledger_fields_fill_rows_and_missing_fields_stay_null(self):
        ledger = {"schema": vs.LEDGER_SCHEMA, "input_sent_us": 0, "inject_us": 2000,
                  "display_us": 12000, "encode_start_us": 15000, "bitstream_ready_us": 20000,
                  "last_datagram_sent_us": 22000, "last_shard_us": 23000, "released_us": 23500,
                  "decoded_us": 26000}
        stages = vs.ledger_stages(ledger)
        self.assertEqual(stages["Reassembly"], 0.5)
        self.assertNotIn("Present", stages)
        self.assertEqual(vs.ledger_stages({"inject_us": 1}), {})
        b = vs.build_budget({"rows": [breakdown_row()], "ledgers": [stages]}, None)
        rows = rows_named(b)
        self.assertEqual(rows["Reassembly"]["cmux"]["source"], "ledger")
        self.assertEqual(rows["Input"]["cmux"]["p50"], 2.0)
        self.assertIn("null", rows["Present"]["cmux"])
        self.assertEqual(rows["Total"]["cmux"]["to"], "decoded")  # no presented_us: not the ledger

    @_fork_case("BudgetTable")
    def test_run_stage_ledger_fills_rows_no_sample_ledger_does(self):
        def summary(frames, reassembly_p95):
            return {"schema": vs.LEDGER_SCHEMA, "clock": "host monotonic", "frames": frames,
                    "stages": [
                        {"stage": "Reassembly", "n": frames, "p50_ms": 1.234, "p95_ms": reassembly_p95},
                        {"stage": "Input", "n": 0, "p50_ms": None, "p95_ms": None},
                        {"stage": "Total", "n": frames, "p50_ms": 30.0, "p95_ms": 40.0}]}
        b = vs.build_budget({"rows": [breakdown_row()],
                             "summaries": [summary(50, 9.0), summary(400, 5.5), {"schema": "other"}]},
                            None)
        rows = rows_named(b)
        cell = rows["Reassembly"]["cmux"]
        self.assertEqual((cell["source"], cell["n"], cell["p50"], cell["p95"], cell["trials"]),
                         ("ledger", 400, 1.23, 5.5, 2))
        # A stage the summary did not measure keeps the breakdown; Total is never the summary's.
        self.assertEqual(rows["Input"]["cmux"]["source"], "up + inject")
        self.assertEqual(rows["Total"]["cmux"]["source"], "total")
        # A per-sample ledger, when there is one, still wins.
        b = vs.build_budget({"rows": [breakdown_row()], "ledgers": [{"Reassembly": 0.5}],
                             "summaries": [summary(400, 5.5)]}, None)
        self.assertEqual(rows_named(b)["Reassembly"]["cmux"]["p50"], 0.5)
        self.assertNotIn("trials", rows_named(b)["Reassembly"]["cmux"])

    @_fork_case("BudgetTable")
    def test_skipped_stacks_say_why(self):
        b = vs.build_budget(None, {"skipped": "skipped: no --vnc-user"})
        rows = rows_named(b)
        self.assertEqual(rows["Total"]["apple"]["null"], "skipped: no --vnc-user")
        self.assertEqual(rows["Total"]["cmux"]["null"], "not run (--stacks)")
        self.assertEqual(b["mbps"]["apple"]["null"], "skipped: no --vnc-user")

    @_fork_case("BudgetTable")
    def test_mbps_and_quality(self):
        motion = [{"mbit_per_s": 10.0, "mbit_per_s_peak": 18.0}, {"mbit_per_s": 12.0, "mbit_per_s_peak": 20.0}]
        scores = [{"frame_score": 0.9, "text_cer": 0.1}, {"frame_score": 0.8, "text_null": "x"}]
        b = vs.build_budget({"rows": [], "motion_rows": motion, "scores": scores}, None)
        self.assertEqual(b["mbps"]["cmux"], {"avg": 11.0, "peak": 20.0, "n": 2})
        self.assertEqual(b["quality"]["cmux"]["frame_score"]["min"], 0.8)
        self.assertEqual(b["quality"]["cmux"]["text_cer"]["n"], 1)
        b = vs.build_budget({"rows": [], "quality_null": "old marker"}, None)
        self.assertEqual(b["quality"]["cmux"]["frame_score"]["null"], "old marker")

    @_fork_case("BudgetTable")
    def test_format_names_every_row_and_footnotes_each_null(self):
        b = vs.build_budget({"rows": [breakdown_row()]}, {"g2g": [25.0]}, label="before", rev="0123456789abcdef")
        text = "\n".join(vs.format_budget(b))
        for name in ("Input", "Screen", "Capture", "Encode", "Send", "Network", "Reassembly", "Decode",
                     "Present", "Total", "Mbps", "frame score", "text error"):
            self.assertIn(name, text)
        self.assertIn("before @ 0123456789ab", text)
        self.assertIn("34 / 34 (to decoded)", text)
        notes = [line for line in text.splitlines() if "] null: " in line]
        self.assertTrue(notes)
        for line in notes:
            n = line.split("]")[0].split("[")[1]
            self.assertIn(f"null [{n}]", text)


class Compare(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is Compare:
            _ensure_fork_pool()

    def write(self, d, name, budget, extra=()):
        path = os.path.join(d, name)
        with open(path, "w") as f:
            for rec in extra:
                f.write(json.dumps(rec) + "\n")
            f.write(json.dumps({"budget": budget}) + "\n")
        return path

    @_fork_case("Compare")
    def test_side_by_side_with_change(self):
        with tempfile.TemporaryDirectory() as d:
            before = vs.build_budget({"rows": [breakdown_row(send=240.0, total=270.0)]},
                                     {"g2g": [150.0]}, label="before")
            after = vs.build_budget({"rows": [breakdown_row(send=6.0, total=36.0)]},
                                    {"g2g": [150.0]}, label="after")
            pb = self.write(d, "b.jsonl", before, [{"clock": {}}, {"summary": {}, "rtt": {}}])
            pa = self.write(d, "a.jsonl", after)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                vs.cmd_compare(argparse.Namespace(before=pb, after=pa, json=False))
            text = out.getvalue()
            self.assertIn("before -> after", text)
            send = next(line for line in text.splitlines() if line.strip().startswith("Send"))
            self.assertIn("240 / 240", send)
            self.assertIn("-234", send)
            reasm = next(line for line in text.splitlines() if line.strip().startswith("Reassembly"))
            self.assertIn("null", reasm)

    @_fork_case("Compare")
    def test_file_without_budget_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "x.jsonl")
            with open(p, "w") as f:
                f.write(json.dumps({"summary": {}, "rtt": {}}) + "\n")
            with self.assertRaises(SystemExit):
                vs.load_budget(p)


GEO = {"display_pt": [400, 300], "stream_width_px": 800, "bar_pt": 48, "step_pt": 8,
       "bars_top_pt": 64, "panel_pt": [100, 110, 200, 80], "lines": 2, "line_pt": 36,
       "pad_pt": 4, "font_pt": 28, "tick_driven": True}
ORIGIN, CELL = (0, 0), 32


def render(counter, geo=GEO, marker=None):
    """A frame of the marker's motion scene for COUNTER, in stream pixels (2 px a point)."""
    scale = geo["stream_width_px"] / geo["display_pt"][0]
    w, h = int(geo["display_pt"][0] * scale), int(geo["display_pt"][1] * scale)
    rgb = bytearray([31, 31, 31] * (w * h))
    bar, period = geo["bar_pt"], geo["bar_pt"] * 2
    start = -bar + (counter * geo["step_pt"]) % period
    for y in range(int(geo["bars_top_pt"] * scale), h):
        for x in range(w):
            if ((x + 0.5) / scale - start) % period < bar:
                rgb[(y * w + x) * 3:(y * w + x) * 3 + 3] = bytes([200, 120, 90])
    value = counter if marker is None else marker
    bits = [(value >> i) & 1 == 1 for i in range(16)] + list(vs.GUARD)
    for i, on in enumerate(bits):
        for y in range(CELL):
            for x in range(i * CELL, (i + 1) * CELL):
                rgb[(y * w + x) * 3:(y * w + x) * 3 + 3] = bytes([255] * 3 if on else [0] * 3)
    return w, h, bytes(rgb)


def write_ppm(path, w, h, rgb):
    with open(path, "wb") as f:
        f.write(f"P6\n{w} {h}\n255\n".encode() + rgb)


class FrameScore(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is FrameScore:
            _ensure_fork_pool()

    @_fork_case("FrameScore")
    def test_motion_line_matches_the_marker(self):
        self.assertEqual(vs.motion_line(12), "row 00012 the quick brown fox 084")
        self.assertEqual(vs.motion_truth(99999, 2).splitlines()[1], "row 00000 the quick brown fox 000")

    @_fork_case("FrameScore")
    def test_matching_frame_scores_one_and_a_stale_one_less(self):
        w, h, rgb = render(5)
        self.assertEqual(vs.frame_score(rgb, w, h, GEO, 5), 1.0)
        self.assertLess(vs.frame_score(rgb, w, h, GEO, 7), 0.9)

    @_fork_case("FrameScore")
    def test_score_frame_reads_counter_and_runs_ocr_on_the_panel(self):
        with tempfile.TemporaryDirectory() as d:
            ppm = os.path.join(d, "f.ppm")
            write_ppm(ppm, *render(9))
            out = vs.score_frame(ppm, GEO, ORIGIN, CELL)
            self.assertEqual(out["counter"], 9)
            self.assertEqual(out["frame_score"], 1.0)
            self.assertIn("screen-eval-ocr", out["text_null"])
            # A fake OCR: CER 0 when the truth file is the source's lines for counter 9.
            ocr = os.path.join(d, "ocr")
            with open(ocr, "w") as f:
                f.write(textwrap.dedent(f"""\
                    #!{sys.executable}
                    import json, sys
                    truth = open(sys.argv[3]).read()
                    open(sys.argv[1], "rb").read(2) == b"P6" or sys.exit(2)
                    print(json.dumps({{"viewer_cer_vs_truth": 0.0 if truth.startswith("row 00009") else 0.5}}))
                    """))
            os.chmod(ocr, 0o755)
            out = vs.score_frame(ppm, GEO, ORIGIN, CELL, ocr)
            self.assertEqual((out["text_cer"], out["text_cer_prev"]), (0.0, 0.5))
            self.assertEqual(sorted(os.listdir(d)), ["f.ppm", "ocr"])  # crop and truth removed

    @_fork_case("FrameScore")
    def test_frame_without_marker_or_tick_is_null(self):
        with tempfile.TemporaryDirectory() as d:
            ppm = os.path.join(d, "f.ppm")
            w, h, rgb = render(3)
            write_ppm(ppm, w, h, bytes([128]) * len(rgb))
            self.assertIn("marker", vs.score_frame(ppm, GEO, ORIGIN, CELL)["frame_null"])
            write_ppm(ppm, w, h, rgb)
            self.assertIn("--tick", vs.score_frame(ppm, dict(GEO, tick_driven=False), ORIGIN, CELL)["frame_null"])

    @_fork_case("FrameScore")
    def test_motion_geometry_line(self):
        log = "marker: x\nmotion-geometry " + json.dumps(GEO) + "\nmarker-origin 0,50 click-at 704,66\n"
        self.assertEqual(vs.motion_geometry(log), GEO)
        self.assertIsNone(vs.motion_geometry("marker-origin 0,50\n"))

    @_fork_case("FrameScore")
    def test_marker_refresh_line_gives_the_host_display_rate(self):
        # A 30 Hz mode doubles the Screen stage; the row has to say which rate the host ran.
        self.assertEqual(vs.marker_refresh("refresh-hz 60 mode-hz 30"), {"refresh_hz": 60.0, "mode_hz": 30.0})
        self.assertEqual(vs.marker_refresh("refresh-hz 120"), {"refresh_hz": 120.0})
        self.assertEqual(vs.marker_refresh("refresh-hz x mode-hz"), {})

    @_fork_case("FrameScore")
    def test_click_and_scroll_aim_at_the_marker_pad(self):
        # Without --at the bench clicks 960,600, off the marker, and every click/scroll trial is lost.
        at = vs.marker_click_at("marker-origin 0,50 click-at 704,66")
        self.assertEqual(at, [704, 66])
        self.assertIsNone(vs.marker_click_at("marker-origin 0,50"))
        self.assertIsNone(vs.marker_click_at("marker: stream width 1920 px"))
        for kind in ("click", "scroll"):
            self.assertEqual(vs.bench_input(kind, 30, at), f"--input {kind} --samples 30 --at 704,66")
        self.assertEqual(vs.bench_input("key", 30, at), "--input key --samples 30")
        self.assertEqual(vs.bench_input("click", 30, None), "--input click --samples 30")


FAKE_VNC = '''
import socket, struct

CELLS, CELL, OX, OY = 20, 32, 0, 0
W, H = CELL * 24, CELL
STATE = {"events": [], "reads": 0, "stall_after": None, "needs_focus": True}


class Desktop:
    def __init__(self):
        self.width, self.height = W, H
        self.rgb = bytearray(W * H * 3)


class TcpTransport:
    def __init__(self, host, port, timeout):
        self.sock, self.peer = socket.socketpair()

    def set_timeout(self, t):
        self.sock.settimeout(t)

    def close(self):
        self.sock.close()
        self.peer.close()


class RfbClient:
    def __init__(self, transport, password, username, auth, encodings):
        self.t = transport
        self.security_type = 30
        self.desktop = None
        self.counter = 7
        self.focused = not STATE["needs_focus"]
        self.wanted = False
        self.shown = None
        self.pressed = False

    def connect(self):
        self.desktop = Desktop()

    def _draw(self):
        bits = [(self.counter >> i) & 1 == 1 for i in range(16)] + [True, False, True, False]
        for i, on in enumerate(bits):
            for x in range(i * CELL, (i + 1) * CELL):
                o = ((OY + CELL // 2) * W + x) * 3
                self.desktop.rgb[o:o + 3] = bytes([255] * 3 if on else [0] * 3)

    def _maybe_update(self):
        if self.wanted and self.counter != self.shown:
            self.wanted = False
            self.t.peer.send(b"u")

    def send(self, data):
        if data[0] == 3:
            self.wanted = True
            if data[1] == 0:
                self.shown = None
            self._maybe_update()

    def key(self, keysym, down):
        STATE["events"].append(("key", down))
        if down and self.focused:
            self.counter = (self.counter + 1) & 0xFFFF
            self._maybe_update()

    def pointer(self, x, y, mask):
        STATE["events"].append(("pointer", x, y, mask))
        if mask and not self.pressed and x >= CELL * CELLS:
            self.focused = True
            self.counter = (self.counter + 1) & 0xFFFF
            self._maybe_update()
        self.pressed = bool(mask)

    def read_message(self):
        STATE["reads"] += 1
        if STATE["stall_after"] is not None and STATE["reads"] > STATE["stall_after"]:
            raise socket.timeout("timed out mid-message")
        self.t.sock.recv(1)
        self._draw()
        self.shown = self.counter
        return 0

    def close(self):
        self.t.close()
'''


class RfbLeg(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is RfbLeg:
            _ensure_fork_pool()

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.dir = tempfile.TemporaryDirectory()
        self.vnc = os.path.join(self.dir.name, "cua-vnc")
        with open(self.vnc, "w") as f:
            f.write(FAKE_VNC)
        pw = os.path.join(self.dir.name, "pw")
        with open(pw, "w") as f:
            f.write("secret\n")
        os.chmod(pw, 0o600)
        self.env = {"VNC_USERNAME": "u", "VNC_PASSWORD_FILE": pw}
        os.environ.update(self.env)

    def tearDown(self):
        if not hasattr(self, "env"):
            return
        for k in self.env:
            os.environ.pop(k, None)
        sys.modules.pop("cua_vnc", None)
        self.dir.cleanup()

    def bench(self, mode="key", inp="key", samples=4, stall_after=None):
        vs.load_cua_vnc(self.vnc)  # the module rfb-bench will load: reset its state first
        args = argparse.Namespace(cua_vnc=self.vnc, host="h", port=5900, origin=[0, 0], cell=32,
                                  mode=mode, input=inp, samples=samples, duration_s=0.3)
        real_load = vs.load_cua_vnc

        def load(path):
            mod = real_load(path)
            mod.STATE["stall_after"] = stall_after
            self.state = mod.STATE
            return mod

        vs.load_cua_vnc = load
        out = io.StringIO()
        try:
            with contextlib.redirect_stdout(out):
                vs.cmd_rfb_bench(args)
        finally:
            vs.load_cua_vnc = real_load
        return json.loads(out.getvalue().strip().splitlines()[-1])

    @_fork_case("RfbLeg")
    def test_keys_are_timed_only_after_a_focus_click_on_the_pad(self):
        rep = self.bench()
        self.assertTrue(rep["focus_click"])
        self.assertEqual(rep["lost"], 0)
        self.assertEqual(len(rep["key_to_frame_ms"]), 4)
        first = self.state["events"][0]
        self.assertEqual(first, ("pointer", 32 * 22, 16, 1))
        keys = [i for i, e in enumerate(self.state["events"]) if e[0] == "key"]
        self.assertGreater(keys[0], 1)

    @_fork_case("RfbLeg")
    def test_click_mode_times_pad_clicks(self):
        rep = self.bench(inp="click")
        self.assertEqual(rep["input"], "click")
        self.assertNotIn("focus_click", rep)
        self.assertEqual((rep["lost"], len(rep["key_to_frame_ms"])), (0, 4))
        self.assertFalse(any(e[0] == "key" for e in self.state["events"]))

    @_fork_case("RfbLeg")
    def test_a_stall_mid_message_ends_the_trial(self):
        rep = self.bench(samples=10, stall_after=4)
        self.assertIn("stalled", rep)
        self.assertEqual(self.state["reads"], 5)  # no read after the stalled one
        self.assertLess(len(rep["key_to_frame_ms"]), 10)
        self.assertGreaterEqual(rep["lost"], 1)

    @_fork_case("RfbLeg")
    def test_rfb_next_waits_outside_the_read(self):
        a, b = socket.socketpair()
        try:
            calls = []

            class T:
                sock = a

                def set_timeout(self, t):
                    calls.append(t)

            class C:
                t = T()

                def read_message(self):
                    calls.append("read")
                    return a.recv(1)[0]

            self.assertIsNone(vs.rfb_next(C(), 0.05))
            self.assertEqual(calls, [])
            b.send(b"\x00")
            self.assertEqual(vs.rfb_next(C(), 0.05), 0)
            self.assertEqual(calls, [vs.RFB_MESSAGE_S, "read"])
        finally:
            a.close()
            b.close()


class RfbViewerLeg(unittest.TestCase):
    """rfb-bench without cua-vnc: the in-repo rfb-viewer.py client against a fake Apple RFB server."""

    @classmethod
    def setUpClass(cls):
        if cls is RfbViewerLeg:
            _ensure_fork_pool()

    CELL, W = 32, 32 * 24

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.dir = tempfile.TemporaryDirectory()
        pw = os.path.join(self.dir.name, "pw")
        with open(pw, "w") as f:
            f.write("secret\n")
        os.chmod(pw, 0o600)
        self.env = {"VNC_USERNAME": "u", "VNC_PASSWORD_FILE": pw}
        os.environ.update(self.env)
        self.lsock = socket.socket()
        self.lsock.bind(("127.0.0.1", 0))
        self.lsock.listen(1)
        self.events = []
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def tearDown(self):
        if not hasattr(self, "env"):
            return
        for k in self.env:
            os.environ.pop(k, None)
        sys.modules.pop("rfb_viewer", None)
        self.lsock.close()
        self.dir.cleanup()

    def serve(self):
        import struct
        conn, _ = self.lsock.accept()
        f = conn.makefile("rb")
        counter, wanted, shown, focused, pressed = 7, None, None, False, False

        def frame(rect):
            x, y, w, h = rect
            bits = [(counter >> i) & 1 == 1 for i in range(16)] + [True, False, True, False]
            row = bytearray()
            for px in range(x, x + w):
                i = px // self.CELL
                row += b"\xff\xff\xff\x00" if i < len(bits) and bits[i] else b"\x00\x00\x00\x00"
            conn.sendall(struct.pack("!BxH", 0, 1) + struct.pack("!HHHHi", x, y, w, h, 0) + bytes(row) * h)

        try:
            conn.sendall(b"RFB 003.889\n")
            f.read(12)
            conn.sendall(b"\x01\x1e")
            self.events.append(("security", f.read(1)[0]))
            prime = (0xFFFFFFFFFFFFFFC5).to_bytes(8, "big")
            conn.sendall(struct.pack("!HH", 2, 8) + prime + (5).to_bytes(8, "big"))
            f.read(128 + 8)
            conn.sendall(b"\0\0\0\0")
            f.read(1)
            conn.sendall(struct.pack("!HH", self.W, self.CELL) + bytes(16) + struct.pack("!I", 0))
            f.read(20)
            n = struct.unpack("!xxH", f.read(4))[0]
            f.read(4 * n)
            while True:
                kind = f.read(1)
                if not kind:
                    return
                if kind[0] == 3:
                    inc, *rect = struct.unpack("!BHHHH", f.read(9))
                    wanted = tuple(rect)
                    if not inc:
                        shown = None
                elif kind[0] == 4:
                    down, sym = struct.unpack("!BxxI", f.read(7))
                    self.events.append(("key", down))
                    if down and focused:
                        counter = (counter + 1) & 0xFFFF
                elif kind[0] == 5:
                    mask, x, y = struct.unpack("!BHH", f.read(5))
                    self.events.append(("pointer", x, y, mask))
                    if mask and not pressed and x >= self.CELL * vs.CELLS:
                        focused = True
                        counter = (counter + 1) & 0xFFFF
                    pressed = bool(mask)
                if wanted and counter != shown:
                    frame(wanted)
                    wanted, shown = None, counter
        except OSError:
            pass
        finally:
            conn.close()

    @_fork_case("RfbViewerLeg")
    def test_keys_are_timed_through_rfb_viewer_without_cua_vnc(self):
        args = argparse.Namespace(cua_vnc=None, rfb_viewer=vs.RFB_VIEWER, host="127.0.0.1",
                                  port=self.lsock.getsockname()[1], origin=[0, 0], cell=self.CELL,
                                  mode="key", input="key", samples=4, duration_s=0.3)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            vs.cmd_rfb_bench(args)
        rep = json.loads(out.getvalue().strip().splitlines()[-1])
        self.assertNotIn("error", rep)
        self.assertEqual(rep["security_type"], 30)
        self.assertTrue(rep["focus_click"])
        self.assertEqual((rep["lost"], len(rep["key_to_frame_ms"])), (0, 4))
        self.assertEqual(self.events[0], ("security", 30))
        self.assertEqual(self.events[1], ("pointer", 32 * 22, 16, 1))

    @_fork_case("RfbViewerLeg")
    def test_a_missing_cua_vnc_falls_back_to_rfb_viewer(self):
        args = argparse.Namespace(cua_vnc=os.path.join(self.dir.name, "absent"), rfb_viewer=None,
                                  host="127.0.0.1", port=self.lsock.getsockname()[1], origin=[0, 0],
                                  cell=self.CELL, mode="key", input="click", samples=2, duration_s=0.3)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            vs.cmd_rfb_bench(args)
        rep = json.loads(out.getvalue().strip().splitlines()[-1])
        self.assertEqual((rep.get("error"), rep["lost"]), (None, 0))


class TailnetHostIpTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is TailnetHostIpTests:
            _ensure_fork_pool()

    @_fork_case("TailnetHostIpTests")
    def test_only_cgnat_addresses_count_as_tailnet(self):
        self.assertTrue(vs.tailnet("100.64.0.1"))
        self.assertTrue(vs.tailnet("100.127.255.254"))
        self.assertFalse(vs.tailnet("100.128.0.1"))
        self.assertFalse(vs.tailnet("172.20.21.250"))
        self.assertFalse(vs.tailnet("cmux20"))

    def clock_failure(self, host_ip):
        with self.assertRaises(RuntimeError) as cm, contextlib.redirect_stderr(io.StringIO()):
            vs.Orchestrator.clock(self.clock_rig(host_ip)[0])
        return str(cm.exception)

    def clock_rig(self, host_ip, refused=False, tcp_answers=False):
        """An Orchestrator stand-in whose UDP clock gets no replies; REFUSED: the host's clock-serve says its reply
        was refused; TCP_ANSWERS: the viewer's clock-probe --tcp answers."""
        import queue
        import types
        cmds = []

        def popen(cmd):
            cmds.append(cmd)
            srv = types.SimpleNamespace(lines=queue.Queue(), terminate=lambda: None)
            srv.lines.put('{"listening": 4000}')
            if refused and "--tcp" not in cmd:
                srv.lines.put('{"reply_error": "OSError: [Errno 65] No route to host", "to": "192.0.2.9"}')
            return srv

        def run(cmd, timeout=120):
            cmds.append(cmd)
            if tcp_answers and "--tcp" in cmd:
                return '{"offset_ns": 1000, "rtt_ns": 400000, "replies": 5}\n'
            raise RuntimeError("viewer: clock-probe: exit 1: no clock replies")
        me = types.SimpleNamespace(
            a=types.SimpleNamespace(host="mac-a", host_ip=host_ip, clock_count=5),
            py="python3", me="screen-share-vs.py",
            host=types.SimpleNamespace(popen=popen),
            viewer=types.SimpleNamespace(run=run), CLOCK_TRIES=2)
        me.clock_over_peer = lambda: False
        me.clock_once = lambda: vs.Orchestrator.clock_once(me)
        me.clock_once_tcp_to_host = lambda: vs.Orchestrator.clock_once_tcp_to_host(me)
        return me, cmds

    def test_a_refused_udp_clock_reply_is_named_and_the_clock_falls_back_to_tcp(self):
        # 2026-12-09: every rate run with one host died at "no clock replies"; its python's replies were refused.
        me, cmds = self.clock_rig("192.0.2.10", refused=True, tcp_answers=True)
        r = vs.Orchestrator.clock_once(me)
        self.assertEqual((r["offset_ns"], r["path"]), (1000, "tcp viewer->host"))
        self.assertIn("Errno 65", r["udp_error"])
        self.assertIn("clock-serve --tcp --bind 192.0.2.10", cmds[2])
        self.assertIn("clock-probe --tcp --addr 192.0.2.10:4000", cmds[3])

    def test_a_clock_failure_over_udp_and_tcp_names_both(self):
        msg = self.clock_failure("192.0.2.10")
        self.assertIn("no clock replies", msg)
        self.assertIn("the TCP clock to 192.0.2.10 failed too", msg)

    @_fork_case("TailnetHostIpTests")
    def test_a_clock_failure_on_a_tailnet_host_ip_names_the_cause(self):
        msg = self.clock_failure("100.101.102.103")
        self.assertIn("no clock replies", msg)
        self.assertIn("LAN address", msg)

    @_fork_case("TailnetHostIpTests")
    def test_a_clock_failure_on_a_lan_host_ip_is_left_as_is(self):
        self.assertNotIn("LAN address", self.clock_failure("192.0.2.10"))


class ClockServeStartFailure(unittest.TestCase):
    """A clock server that prints no `listening` line: the error says how it ended and its stderr."""

    @classmethod
    def setUpClass(cls):
        if cls is ClockServeStartFailure:
            _ensure_fork_pool()


    @_fork_case("ClockServeStartFailure")
    def test_a_dead_clock_server_names_its_exit_and_stderr(self):
        import types
        srv = vs.Remote("here", "local").popen("echo 'cannot open file /Library/Application' >&2; exit 2")
        me = types.SimpleNamespace(a=types.SimpleNamespace(host="mac-a", host_ip="127.0.0.1"),
                                   py="python3", me="x.py", host=types.SimpleNamespace(popen=lambda cmd: srv))
        me.clock_over_peer = lambda: False
        with self.assertRaises(RuntimeError) as cm:
            vs.Orchestrator.clock_once(me)
        msg = str(cm.exception)
        self.assertIn("did not start: None; exit 2, stderr: cannot open file /Library/Application", msg)

    @_fork_case("ClockServeStartFailure")
    def test_a_silent_clock_server_says_no_stderr(self):
        srv = vs.Remote("here", "local").popen("exit 0")
        self.assertEqual(vs.popen_failure(srv), "; exit 0, no stderr")


class RootQuoting(unittest.TestCase):
    """--root goes unquoted into remote commands: setup refuses one a shell would split."""

    @classmethod
    def setUpClass(cls):
        if cls is RootQuoting:
            _ensure_fork_pool()


    def setup_with(self, root):
        import types
        r = types.SimpleNamespace(run=lambda cmd: "/Library/Application Support/w/home", put=lambda *a, **k: None)
        me = types.SimpleNamespace(root=root, me=f"{root}/screen-share-vs.py", host=r, viewer=r,
                                   a=types.SimpleNamespace(bin=None, host_bin=None, marker_src=None),
                                   synthetic=True, marker_bin=None, ocr_bin=None, locate_bin=None)
        return vs.Orchestrator.setup(me)

    @_fork_case("RootQuoting")
    def test_a_home_with_a_space_is_refused_by_name(self):
        with self.assertRaises(SystemExit) as cm:
            self.setup_with("cmux-rd-test")
        self.assertIn("Application Support/w/home/cmux-rd-test", str(cm.exception))

    @_fork_case("RootQuoting")
    def test_a_tmp_root_passes(self):
        import types
        calls = []
        r = types.SimpleNamespace(run=calls.append, put=lambda *a, **k: None)
        me = types.SimpleNamespace(root="/tmp/ssvp-rd.Ab12_x", me="/tmp/ssvp-rd.Ab12_x/screen-share-vs.py",
                                   host=r, viewer=r, a=types.SimpleNamespace(bin=None, host_bin=None, marker_src=None,
                                                                              cua_vnc=None, rfb_viewer="/nonexistent"),
                                   synthetic=True, marker_bin=None, ocr_bin=None, locate_bin=None)
        vs.Orchestrator.setup(me)
        self.assertTrue(calls)


class BudgetInputTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is BudgetInputTests:
            _ensure_fork_pool()

    @_fork_case("BudgetInputTests")
    def test_budget_names_the_input_kind_and_pair(self):
        b = vs.build_budget({"rows": [breakdown_row()]}, None, cmux_input="scroll", host="mac-a", viewer="mac-b")
        self.assertEqual((b["input"], b["host"], b["viewer"]), ("scroll", "mac-a", "mac-b"))

    @_fork_case("BudgetInputTests")
    def test_budget_input_defaults_to_key(self):
        self.assertEqual(vs.build_budget({"rows": [breakdown_row()]}, None)["input"], "key")

    @_fork_case("BudgetInputTests")
    def test_budget_names_the_encode_profile(self):
        b = vs.build_budget({"rows": [breakdown_row()]}, None, encode_profile="ultra")
        self.assertEqual(b["encode_profile"], "ultra")
        self.assertIsNone(vs.build_budget({"rows": [breakdown_row()]}, None)["encode_profile"])


class FakeRelay(vs.SpoolRemote):
    """A SpoolRemote whose relay is a local shell: each run is one `reach` call's command,
    refused with "nothing was run" for the first FAILS calls."""

    def __init__(self, fails=0):
        super().__init__("fake-mac")
        self.calls, self.fails = [], fails

    def argv(self, cmd):
        self.calls.append(cmd)
        if self.fails:
            self.fails -= 1
            return ["sh", "-c", "echo 'reach: refused: nothing was run' >&2; exit 4"]
        return ["sh", "-c", cmd]


class SpoolTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is SpoolTests:
            _ensure_fork_pool()

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.mkdtemp()
        self.sleep = vs.time.sleep
        vs.time.sleep = lambda s: None

    def tearDown(self):
        if not hasattr(self, "sleep"):
            return
        vs.time.sleep = self.sleep

    @_fork_case("SpoolTests")
    def test_put_chunks_under_the_relay_command_limit(self):
        relay = FakeRelay()
        src = os.path.join(self.tmp, "blob")
        with open(src, "wb") as f:
            f.write(os.urandom(100_000))  # random: gzip cannot shrink it below several chunks
        dst = os.path.join(self.tmp, "out", "blob")
        relay.put(src, dst)
        with open(src, "rb") as a, open(dst, "rb") as b:
            self.assertEqual(a.read(), b.read())
        self.assertGreater(len(relay.calls), 4)
        self.assertTrue(all(len(c.encode()) <= 16384 for c in relay.calls), "a call over the relay's 16 KiB")

    @_fork_case("SpoolTests")
    def test_run_retries_a_refusal_that_ran_nothing(self):
        relay = FakeRelay(fails=2)
        self.assertEqual(relay.run("printf ok"), "ok")
        self.assertEqual(len(relay.calls), 3)

    @_fork_case("SpoolTests")
    def test_run_does_not_retry_a_command_that_failed(self):
        relay = FakeRelay()
        with self.assertRaises(RuntimeError):
            relay.run("exit 3")
        self.assertEqual(len(relay.calls), 1)

    @_fork_case("SpoolTests")
    def test_popen_feeds_stdin_and_reads_lines_to_exit(self):
        if not os.path.exists("/usr/bin/python3"):
            self.skipTest("the runner is started with /usr/bin/python3")
        relay = FakeRelay()
        p = relay.popen("read a; echo got:$a; echo second")
        p.stdin.write("hello\n")
        p.stdin.flush()
        p.stdin.close()
        self.assertEqual(p.wait(timeout=30), 0)
        lines = []
        while True:
            line = p.lines.get(timeout=5)
            if line is None:
                break
            lines.append(line)
        self.assertEqual(lines, ["got:hello\n", "second\n"])


APP = "/Users/u/ss-ultra/cmux DEV ssultra54ea.app"


def run_argv(*extra):
    return ["run", "--host", "cmux20", "--viewer", "cmux17", "--host-ip", "10.0.0.20", *extra]


class AppViewerArgs(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is AppViewerArgs:
            _ensure_fork_pool()

    @_fork_case("AppViewerArgs")
    def test_flags_reach_the_run_namespace(self):
        a = vs.build_parser().parse_args(run_argv(
            "--app-viewer", APP, "--app-viewer-env", "CMUX_AUTH_CREDENTIALS_FILE=/tmp/c.json",
            "--app-host-app", "/Applications/cmux DEV host.app", "--presented-input", "click",
            "--encode-profile", "ultra", "--max-fps", "120"))
        self.assertEqual(a.app_viewer, APP)
        self.assertEqual(a.app_viewer_env, ["CMUX_AUTH_CREDENTIALS_FILE=/tmp/c.json"])
        self.assertEqual(a.app_host_app, "/Applications/cmux DEV host.app")
        self.assertEqual(a.presented_input, "click")
        self.assertEqual(a.app_viewer_frame, "0,0,1500,950")
        self.assertFalse(a.app_viewer_background)
        self.assertIs(a.fn, vs.cmd_run)

    @_fork_case("AppViewerArgs")
    def test_defaults_keep_the_old_presented_leg(self):
        a = vs.build_parser().parse_args(run_argv())
        self.assertIsNone(a.app_viewer)
        self.assertEqual(a.presented_input, "key")

    @_fork_case("AppViewerArgs")
    def test_env_takes_only_cmux_variables(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            vs.build_parser().parse_args(run_argv("--app-viewer", APP, "--app-viewer-env", "PATH=/x"))

    @_fork_case("AppViewerArgs")
    def test_app_subcommand_parses(self):
        a = vs.build_parser().parse_args(["app", "rpc", "debug.device_hub", '{"action": "state"}',
                                          "--app", APP])
        self.assertEqual((a.action, a.method, a.params, a.fn), ("rpc", "debug.device_hub",
                                                                '{"action": "state"}', vs.cmd_app))

    @_fork_case("AppViewerArgs")
    def test_app_viewer_needs_marker_locate_and_no_presented_pid(self):
        with tempfile.TemporaryDirectory() as tools:
            a = vs.build_parser().parse_args(run_argv("--app-viewer", APP, "--tools", tools))
            with self.assertRaises(SystemExit) as e:
                vs.Orchestrator(a)
            self.assertIn("screen-eval-marker-locate", str(e.exception))
            open(os.path.join(tools, "screen-eval-marker-locate"), "w").close()
            a = vs.build_parser().parse_args(run_argv("--app-viewer", APP, "--tools", tools,
                                                      "--presented-pid", "7"))
            with self.assertRaises(SystemExit):
                vs.Orchestrator(a)


class AppViewerHelpers(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is AppViewerHelpers:
            _ensure_fork_pool()

    @_fork_case("AppViewerHelpers")
    def test_socket_paths_follow_control_socket_path(self):
        self.assertEqual(vs.app_socket_paths("com.cmuxterm.app.debug.ssultra54ea", "/Users/u"),
                         ["/Users/u/.local/state/cmux-next/cmux-debug-ssultra54ea.sock",
                          "/tmp/cmux-debug-ssultra54ea.sock",
                          "/Users/u/.local/state/cmux/cmux-debug-ssultra54ea.sock"])
        # NEXT's folder first: a NIGHTLY from before the move left a dead socket in classic's (12-11).
        self.assertEqual(vs.app_socket_paths("com.cmuxterm.app.nightly", "/Users/u"),
                         ["/Users/u/.local/state/cmux-next/cmux-nightly.sock", "/tmp/cmux-nightly.sock",
                          "/Users/u/.local/state/cmux/cmux-nightly.sock"])
        self.assertEqual(vs.app_socket_paths("com.cmuxterm.app.debug.SS Ultra_1", "/Users/u")[1],
                         "/tmp/cmux-debug-ss-ultra-1.sock")
        self.assertEqual(vs.app_socket_paths("com.cmuxterm.app", "/Users/u"),
                         ["/Users/u/.local/state/cmux-next/cmux.sock", "/Users/u/.local/state/cmux/cmux.sock"])
        long_home = "/Users/" + "u" * 90
        self.assertEqual(vs.app_socket_paths("com.cmuxterm.app.debug.x", long_home),
                         ["/tmp/cmux-debug-x.sock"])

    @_fork_case("AppViewerHelpers")
    def test_app_call_speaks_the_control_socket(self):
        import threading
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "s.sock")
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(path)
            srv.listen(1)
            got = []

            def serve():
                conn, _ = srv.accept()
                got.append(json.loads(conn.makefile().readline()))
                conn.sendall(b'{"id":1,"ok":true,"result":{"tabs":[]}}\n')
                conn.close()

            t = threading.Thread(target=serve)
            t.start()
            try:
                out = vs.app_call([os.path.join(d, "missing.sock"), path], "debug.mac_screen",
                                  {"action": "state"}, timeout=5)
            finally:
                t.join(5)
                srv.close()
        self.assertEqual(out, {"tabs": []})
        self.assertEqual(got, [{"id": 1, "method": "debug.mac_screen", "params": {"action": "state"}}])
        self.assertIn("error", vs.app_call(["/nonexistent.sock"], "x"))

    def launch_release(self, has_state, profile=None, setting=None):
        # A NIGHTLY answers system.ping but not debug.mac_screen.
        calls = []

        def fake_call(paths, method, params=None, timeout=60):
            calls.append(method)
            if method == "debug.mac_screen" or (method == "mac_screen.state" and not has_state):
                return {"error": {"code": "method_not_found", "message": method}}
            if method == "settings.get":
                assert params == {"path": "remote.screenSharingProfile"}, params
                return setting
            return {"pong": True} if method == "system.ping" else {"tabs": []}

        orig, vs.app_call = vs.app_call, fake_call
        orig_id, vs.app_bundle_id = vs.app_bundle_id, lambda app: "com.cmuxterm.app.nightly"
        try:
            with tempfile.TemporaryDirectory() as d:
                argv = ["app", "launch", "--app", os.path.join(d, "cmux NIGHTLY.app")]
                if profile:
                    argv += ["--encode-profile", profile]
                a = vs.build_parser().parse_args(argv)
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    vs.cmd_app(a)
        finally:
            vs.app_call, vs.app_bundle_id = orig, orig_id
        return json.loads(out.getvalue().strip().splitlines()[-1]), calls

    @_fork_case("AppViewerHelpers")
    def test_launch_takes_a_release_app_and_says_so(self):
        got, calls = self.launch_release(True)
        self.assertTrue(got["release"] and got["reused"])
        self.assertNotIn("error", got)
        self.assertEqual(calls, ["system.ping", "debug.mac_screen", "mac_screen.state"])

    @_fork_case("AppViewerHelpers")
    def test_launch_refuses_a_release_app_without_the_state_read(self):
        got, _ = self.launch_release(False)
        self.assertIn("is a Release build without mac_screen.state", got["error"])

    @_fork_case("AppViewerHelpers")
    def test_a_reused_app_proves_its_profile_by_reading_it(self):
        # A pair job's side copy already runs with ultra in its own config: the launch writes
        # nothing, and the app's own settings.get says ultra is what its offer carries.
        got, calls = self.launch_release(True, "ultra", {"path": ["remote", "screenSharingProfile"],
                                                          "exists": True, "value": "ultra"})
        self.assertTrue(got["reused"])
        self.assertEqual(calls[-1], "settings.get")
        self.assertEqual(got["encode_profile_setting"], "ultra")
        self.assertIs(got["encode_profile_applied"], True)

    @_fork_case("AppViewerHelpers")
    def test_a_reused_app_without_the_profile_says_not_applied(self):
        unset, _ = self.launch_release(True, "ultra", {"exists": False, "value": None})
        self.assertEqual(unset["encode_profile_setting"], "balanced")
        self.assertIs(unset["encode_profile_applied"], False)
        other, _ = self.launch_release(True, "ultra", {"exists": True, "value": "low-latency"})
        self.assertEqual(other["encode_profile_setting"], "low-latency")
        self.assertIs(other["encode_profile_applied"], False)
        # Unset is the default profile, so asking for balanced is applied.
        dflt, _ = self.launch_release(True, "balanced", {"exists": False, "value": None})
        self.assertIs(dflt["encode_profile_applied"], True)

    @_fork_case("AppViewerHelpers")
    def test_a_failed_profile_read_keeps_what_the_launch_wrote(self):
        got, _ = self.launch_release(True, "ultra", {"error": {"code": "method_not_found"}})
        self.assertIs(got["encode_profile_applied"], False)  # reused: nothing written
        self.assertIn("settings.get", got["encode_profile_setting"]["null"])

    @_fork_case("AppViewerHelpers")
    def test_locate_output(self):
        self.assertEqual(vs.parse_locate("origin 812,402 cell 32 at 868,418\n"), ("812,402", 32, "868,418"))
        self.assertIsNone(vs.parse_locate("no marker\n"))

    @_fork_case("AppViewerHelpers")
    def test_ledger_is_the_newest_logged_line(self):
        def line(msg):
            return json.dumps({"eventMessage": msg})
        led = {"schema": vs.LEDGER_SCHEMA, "stages": [{"stage": "Present", "n": 4, "p50_ms": 7, "p95_ms": 9}]}
        text = "\n".join([line("other"), line("stage ledger: " + json.dumps({"schema": "old"})),
                          "not json", line("stage ledger: " + json.dumps(led))])
        self.assertEqual(vs.app_ledger_from_log(text), (led, 2))
        self.assertEqual(vs.app_ledger_from_log(""), (None, 0))


class FakeMac:
    """A Remote whose `screen-share-vs.py app ...` and observe calls answer like the app would."""

    def __init__(self, name, answer):
        self.name, self.answer, self.calls = name, answer, []

    def run(self, cmd, timeout=120, stdin=None):
        self.calls.append(cmd)
        return json.dumps(self.answer(cmd)) + "\n" if not cmd.startswith("scutil") else "cmux20\n"


class AppViewerRun(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is AppViewerRun:
            _ensure_fork_pool()

    def orchestrator(self, tools, *extra):
        open(os.path.join(tools, "screen-eval-marker-locate"), "w").close()
        a = vs.build_parser().parse_args(run_argv(
            "--app-viewer", APP, "--tools", tools, "--encode-profile", "ultra", "--root", "/r", *extra))
        return vs.Orchestrator(a)

    def viewer_answer(self, opened, observe=None):
        led = {"schema": vs.LEDGER_SCHEMA, "stages": [{"stage": "Present", "n": 5, "p50_ms": 6.0, "p95_ms": 8.0}]}
        row = {"tab": "t1", "phase": "connected", "has_frame": True, "window_pid": 4242,
               "window_id": 99, "session_scope": "full", "hub_session": "s1", "transport": "rd_wg",
               "path": "direct", "window_on_primary_display": True,
               "decode_ms": {"count": 120, "p50": 2.1, "p95": 3.0, "max": 4.0},
               "glass_ms": {"count": 120, "p50": 9.4, "p95": 14.0, "max": 20.0},
               "decode_present_ms": {"count": 120, "p50": 11.5, "p95": 16.5, "max": 22.0},
               "frame_interval_ms": None}

        def answer(cmd):
            argv = shlex.split(cmd)
            if argv[1:3] == ["observe", "--pid"] or argv[0].endswith("cmux-rd"):
                return observe or {"complete": True, "samples_us": [40000, 50000, 60000], "p50_ms": 50.0}
            self.assertEqual(argv[2:4][0], "app")
            action, app = argv[3], argv[argv.index("--app") + 1]
            self.assertEqual(app, APP)
            vs.build_parser().parse_args(argv[2:])  # what the Mac's copy would parse
            if action == "launch":
                return {"socket": "/tmp/s", "reused": False, "encode_profile_applied": True}
            if action == "locate":
                return {"origin": "812,402", "cell": 32, "at": "868,418"}
            if action == "ledger":
                return {"ledger": led, "lines": 2}
            method, params = argv[4], json.loads(argv[5])
            if method == "debug.device_hub" and params["action"] == "state":
                return {"signed_in": True, "this_device": "V", "devices": [
                    {"id": "H", "name": "cmux20", "online": True, "shared": True}]}
            if method == "debug.device_hub" and params["action"] == "connect":
                opened.append(params)
                return {"ok": True}
            if method == "mac_screen.state":
                # Every build's read: the pane timings come from here, not debug.mac_screen.
                self.assertEqual(params, {"tab": "t1"})
                return {"tabs": [{k: row[k] for k in ("tab", "phase") + vs.APP_TIMING_FIELDS if k in row}]}
            if method == "debug.mac_screen":
                dev = {k: v for k, v in row.items() if k not in vs.APP_TIMING_FIELDS}
                if "tab" in params:
                    return {"tabs": [dev]}
                return {"tabs": [dev] if opened else []}
            return {}
        return answer

    def run_leg(self, o, opened, **kw):
        o.viewer = FakeMac("cmux17", self.viewer_answer(opened, **kw))
        o.host = FakeMac("cmux20", lambda cmd: {"pending_requests": [{"id": "s1"}], "this_device": "H"})
        rigs = []
        o.rig = lambda req, timeout=30: rigs.append(req["cmd"]) or {"ok": True}
        sleeps = []
        orig = vs.time.sleep
        vs.time.sleep = sleeps.append
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                return o.run_presented(), rigs
        finally:
            vs.time.sleep = orig

    @_fork_case("AppViewerRun")
    def test_app_mode_fills_observe_and_labels_the_source(self):
        with tempfile.TemporaryDirectory() as tools:
            o = self.orchestrator(tools, "--presented-input", "click")
            opened = []
            ms, rigs = self.run_leg(o, opened)
        self.assertEqual(ms, [40.0, 50.0, 60.0])
        self.assertEqual(opened, [{"action": "connect", "device": "H", "scope": "full"}])
        self.assertEqual(rigs, ["marker", "stop"])
        observe = [c for c in o.viewer.calls if " observe " in c][0]
        argv = shlex.split(observe)
        for flag, want in (("--pid", "4242"), ("--window", "99"), ("--input", "click"),
                           ("--cell-size", "32"), ("--marker-origin", "812,402"), ("--at", "868,418")):
            self.assertEqual(argv[argv.index(flag) + 1], want, flag)
        launch = shlex.split([c for c in o.viewer.calls if " app launch " in c][0])
        self.assertEqual(launch[launch.index("--encode-profile") + 1], "ultra")
        self.assertNotIn("--background", launch)
        self.assertTrue(any('"quitEndSessions"' in c for c in o.viewer.calls))  # it launched it
        self.assertTrue(any('"end"' in c for c in o.viewer.calls))
        src = o.presented_source
        self.assertEqual((src["kind"], src["pid"], src["window"], src["transport"]), ("app-viewer", 4242, 99, "rd_wg"))
        self.assertTrue(src["encode_profile_applied"])
        b = vs.build_budget({"rows": [breakdown_row()] * 3, "presented": ms,
                             "presented_source": src, "app_ledger": o.app_ledger,
                             "app_timings": o.app_timings}, None)
        total = rows_named(b)["Total"]["cmux"]
        self.assertEqual((total["to"], total["via"], total["p50"]), ("presented", "app-viewer", 50.0))
        self.assertEqual(b["presented_source"]["kind"], "app-viewer")
        self.assertEqual(b["app_ledger"]["stages"]["Present"]["p50"], 6.0)
        text = "\n".join(vs.format_budget(b))
        self.assertIn("presented via app-viewer", text)
        self.assertIn("app viewer ledger: Present 6/8 (n 5)", text)
        self.assertEqual(b["app_timings"]["decode_present_ms"]["p50"], 11.5)
        self.assertNotIn("frame_interval_ms", b["app_timings"])  # null on the pane: left out
        self.assertNotIn("short_window", b["app_timings"])
        self.assertIn("app viewer timings p50/p95: decode 2.1/3 (n 120), glass 9.4/14 (n 120), "
                      "decode_present 11.5/16.5 (n 120)", text)

    def release_viewer(self, opened, window=True, hub_row=None, pane=None, focused=None, focus_shows=True):
        """A NIGHTLY viewer: no debug.*; mac_screen.state carries the hub and the window fields.
        FOCUSED collects tab.focus calls; with FOCUS_SHOWS one gives the pane its window (99)."""
        dev = self.viewer_answer(opened)
        row = {"tab": "t1", "phase": "connected", "has_frame": True, "window_pid": 4242, "window_id": 99,
               "session_scope": "full", "hub_session": "s1", "transport": "rd_wg", "path": "direct",
               "window_on_primary_display": True,
               "decode_present_ms": {"count": 120, "p50": 11.5, "p95": 16.5, "max": 22.0}}
        row.update(pane or {})
        if not window:
            del row["window_id"]

        def answer(cmd):
            argv = shlex.split(cmd)
            if argv[2:3] == ["app"] and argv[3] == "launch":
                return {"socket": "/tmp/s", "reused": False, "release": True}
            if argv[2:3] == ["app"] and argv[3] == "rpc":
                method, params = argv[4], json.loads(argv[5])
                if method.startswith("debug."):
                    return {"error": {"code": "method_not_found", "message": method}}
                if method == "action.run" and params.get("action") == "macScreen.open":
                    opened.append(params)
                    return {"status": "done"}
                if method == "action.run" and params.get("action") == "tab.focus":
                    if focused is not None:
                        focused.append(params)
                    if focus_shows:
                        row["window_id"] = 99
                    return {"status": "done"}
                if method == "mac_screen.state":
                    if hub_row and "error" in hub_row:
                        return hub_row  # the call itself failed
                    hub = {"running": True, "registered": True, "this_device": "V", "devices": [
                        {"id": "H", "name": "cmux20", "online": True, "shared": True, "this": False}]}
                    return {"tabs": [row] if opened else [], "hub": hub if hub_row is None else hub_row}
            return dev(cmd)
        return answer

    @_fork_case("AppViewerRun")
    def test_a_release_viewer_opens_through_macscreen_open(self):
        with tempfile.TemporaryDirectory() as tools:
            o = self.orchestrator(tools)
            opened = []
            o.viewer = FakeMac("cmux17", self.release_viewer(opened))
            o.host = FakeMac("cmux20", lambda cmd: {})
            o.rig = lambda req, timeout=30: {"ok": True}
            orig, vs.time.sleep = vs.time.sleep, lambda s: None
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    ms = o.run_presented()
            finally:
                vs.time.sleep = orig
        self.assertEqual(ms, [40.0, 50.0, 60.0])
        # focus: a "cli" open without it leaves the tab unselected and its pane in no window.
        self.assertEqual(opened, [{"action": "macScreen.open", "origin": "cli", "focus": True,
                                   "args": {"device": "H", "scope": "full", "autoconnect": True}}])
        self.assertFalse(any("debug.device_hub" in c and '"end"' in c for c in o.viewer.calls))
        self.assertFalse(any('"tab.focus"' in c for c in o.viewer.calls))  # shown: no second select
        self.assertEqual((o.presented_source["pid"], o.presented_source["window"]), (4242, 99))
        self.assertEqual(o.app_timings["decode_present_ms"]["p50"], 11.5)

    def run_release(self, viewer, *extra, logs=None):
        with tempfile.TemporaryDirectory() as tools:
            o = self.orchestrator(tools, *extra)
            if logs is not None:
                o.log = logs.append
            o.viewer = FakeMac("viewer-mac", viewer)
            o.host = FakeMac("host-mac", lambda cmd: {})
            o.rig = lambda req, timeout=30: {"ok": True}
            orig, vs.time.sleep = vs.time.sleep, lambda s: None
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    return o, o.run_presented()
            finally:
                vs.time.sleep = orig

    @_fork_case("AppViewerRun")
    def test_a_pane_with_frames_but_no_window_has_its_tab_selected(self):
        # The run: has_frame true, phase connected, window_id null: the tab was never shown.
        focused = []
        o, ms = self.run_release(self.release_viewer([], pane={"window_id": None}, focused=focused))
        self.assertEqual(ms, [40.0, 50.0, 60.0])
        self.assertEqual(focused, [{"action": "tab.focus", "origin": "cli", "focus": True,
                                    "target": {"kind": "tab", "id": "t1"}}])
        self.assertEqual(o.presented_source["window"], 99)

    @_fork_case("AppViewerRun")
    def test_a_pane_that_stays_off_screen_says_window_id_null(self):
        focused = []
        o, ms = self.run_release(self.release_viewer([], pane={"window_id": None}, focused=focused,
                                                     focus_shows=False), "--timeout", "1")
        self.assertIsNone(ms)
        self.assertEqual(len(focused), 1)  # selected once, not on every poll
        why = o.presented_source["null"]
        self.assertIn("pane has no on-screen window (window_id null)", why)
        self.assertNotIn("showed no frame", why)

    def sized_viewer(self, actions, window="{{410, 93}, {1100, 720}}", grows=True, reused=False):
        """A NIGHTLY viewer whose window starts at WINDOW on a 1512x982 main display: zoomWindow
        fills it (GROWS), and each macScreen.open opens a new tab whose stream follows the
        window's width at that open. ACTIONS collects the action.run calls."""
        dev = self.viewer_answer([])
        screen = "{{0, 0}, {1512, 982}}"
        st = {"window": window, "tabs": {}}

        def row(tab):
            return {"tab": tab, "phase": "connected", "has_frame": True, "window_pid": 4242, "window_id": 99,
                    "session_scope": "full", "hub_session": "s-" + tab, "transport": "rd_wg", "path": "direct",
                    "window_on_primary_display": True, "window_frame_points": st["window"],
                    "primary_screen_frame_points": screen, "frame": st["tabs"][tab],
                    "decode_present_ms": {"count": 120, "p50": 11.5, "p95": 16.5, "max": 22.0}}

        def answer(cmd):
            argv = shlex.split(cmd)
            if argv[2:3] == ["app"] and argv[3] == "launch":
                return {"socket": "/tmp/s", "reused": reused, "release": True}
            if argv[2:3] == ["app"] and argv[3] == "rpc":
                method, params = argv[4], json.loads(argv[5])
                if method.startswith("debug."):
                    return {"error": {"code": "method_not_found", "message": method}}
                if method == "action.run":
                    actions.append(params)
                    name = params.get("action") or params.get("id")
                    if name == "macScreen.open":
                        wide = vs.nsrect(st["window"])[2] > 1280
                        st["tabs"][f"t{len(actions)}"] = "3024x1964" if wide else "1280x720"
                    elif name == "zoomWindow" and grows:
                        st["window"] = screen if st["window"] != screen else window
                    elif name == "closeTab":
                        st["tabs"].pop(params["target"]["id"])
                    return {"status": "done"}
                if method == "mac_screen.state":
                    hub = {"running": True, "registered": True, "this_device": "V", "devices": [
                        {"id": "H", "name": run_argv()[2], "online": True, "shared": True, "this": False}]}
                    tabs = [params["tab"]] if "tab" in params else list(st["tabs"])
                    return {"tabs": [row(t) for t in tabs if t in st["tabs"]], "hub": hub}
            return dev(cmd)
        return answer, st

    @_fork_case("AppViewerRun")
    def test_a_small_viewer_window_is_zoomed_and_the_pane_connects_again(self):
        # The run: a 1100x720 window, a 1280x720 stream, and marker-locate found no marker.
        actions = []
        viewer, st = self.sized_viewer(actions)
        logs = []
        o, ms = self.run_release(viewer, logs=logs)
        self.assertEqual(ms, [40.0, 50.0, 60.0])
        names = [p.get("action") or p.get("id") for p in actions]
        self.assertEqual(names, ["macScreen.open", "zoomWindow", "macScreen.open", "closeTab", "quitEndSessions"])
        self.assertEqual(actions[1], {"action": "zoomWindow", "origin": "cli"})
        self.assertEqual(actions[3]["target"], {"kind": "tab", "id": "t1"})  # the first session's tab
        self.assertEqual(list(st["tabs"]), ["t3"])
        rec = [r for r in logs if r.get("mode") == "presented"][-1]
        self.assertEqual(rec["tab"], "t3")  # observe and the timings follow the second pane
        fit = rec["window_fit"]
        self.assertTrue(fit["zoomed"])
        self.assertEqual((fit["stream_before"], fit["stream_after"]), ("1280x720", "3024x1964"))
        self.assertEqual((fit["window_before"], fit["window_after"]),
                         ("{{410, 93}, {1100, 720}}", "{{0, 0}, {1512, 982}}"))
        self.assertEqual(fit["first"]["tab"], "t1")
        self.assertEqual(o.presented_source["window"], 99)

    @_fork_case("AppViewerRun")
    def test_a_full_viewer_window_connects_once(self):
        actions = []
        viewer, _ = self.sized_viewer(actions, window="{{0, 25}, {1512, 932}}")
        _, ms = self.run_release(viewer)
        self.assertEqual(ms, [40.0, 50.0, 60.0])
        self.assertEqual([p.get("action") or p.get("id") for p in actions], ["macScreen.open", "quitEndSessions"])

    @_fork_case("AppViewerRun")
    def test_a_window_that_does_not_grow_keeps_its_first_pane(self):
        actions = []
        viewer, _ = self.sized_viewer(actions, grows=False)
        _, ms = self.run_release(viewer)
        self.assertEqual(ms, [40.0, 50.0, 60.0])
        self.assertEqual([p.get("action") or p.get("id") for p in actions],
                         ["macScreen.open", "zoomWindow", "quitEndSessions"])

    @_fork_case("AppViewerRun")
    def test_a_reused_viewer_gets_its_window_size_back_and_is_not_quit(self):
        actions = []
        viewer, st = self.sized_viewer(actions, reused=True)
        _, ms = self.run_release(viewer)
        self.assertEqual(ms, [40.0, 50.0, 60.0])
        self.assertEqual([p.get("action") or p.get("id") for p in actions],
                         ["macScreen.open", "zoomWindow", "macScreen.open", "closeTab", "zoomWindow"])
        self.assertEqual(st["window"], "{{410, 93}, {1100, 720}}")

    @_fork_case("AppViewerRun")
    def test_nsrect_reads_the_app_rect_string(self):
        self.assertEqual(vs.nsrect("{{410, 93}, {1100, 720}}"), (410.0, 93.0, 1100.0, 720.0))
        self.assertEqual(vs.nsrect("{{0, -25.5}, {1512, 982}}"), (0.0, -25.5, 1512.0, 982.0))
        self.assertIsNone(vs.nsrect(None))
        self.assertIsNone(vs.nsrect("{1100, 720}"))

    @_fork_case("AppViewerRun")
    def test_a_release_viewer_without_window_fields_says_so(self):
        with tempfile.TemporaryDirectory() as tools:
            o = self.orchestrator(tools, "--timeout", "1")
            o.viewer = FakeMac("cmux17", self.release_viewer([], window=False))
            o.host = FakeMac("cmux20", lambda cmd: {})
            o.rig = lambda req, timeout=30: {"ok": True}
            orig, vs.time.sleep = vs.time.sleep, lambda s: None
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertIsNone(o.run_presented())
            finally:
                vs.time.sleep = orig
        self.assertIn("no window_id", o.presented_source["null"])

    def release_hub_failure(self, hub_row):
        """The presented leg's null reason for a Release viewer whose hub row stays HUB_ROW."""
        with tempfile.TemporaryDirectory() as tools:
            o = self.orchestrator(tools)
            o.HUB_WAIT = 0
            opened = []
            o.viewer = FakeMac("viewer-mac", self.release_viewer(opened, hub_row=hub_row))
            o.host = FakeMac("host-mac", lambda cmd: {})
            o.rig = lambda req, timeout=30: {"ok": True}
            orig, vs.time.sleep = vs.time.sleep, lambda s: None
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertIsNone(o.run_presented())
            finally:
                vs.time.sleep = orig
        self.assertEqual(opened, [])  # no pane opened without a registered hub
        return o.presented_source["null"]

    @_fork_case("AppViewerRun")
    def test_a_release_viewer_whose_hub_failed_to_start_names_the_startup_error(self):
        # A signed-in side copy whose device identity failed: the old message blamed the account
        # and asked for CMUX_AUTH_CREDENTIALS_FILE, which a Release copy does not read.
        why = self.release_hub_failure({
            "configured": True, "running": False, "restoring": False,
            "startup_error": "device_identity_keychain_-34018", "devices": [{"id": "X", "name": "n"}]})
        self.assertIn("device hub did not start", why)
        self.assertIn('startup_error="device_identity_keychain_-34018"', why)
        self.assertNotIn("CMUX_AUTH_CREDENTIALS_FILE", why)
        self.assertNotIn("devices", why)  # readiness fields only

    @_fork_case("AppViewerRun")
    def test_a_release_viewer_hub_states_each_name_their_step(self):
        cases = (
            ({"configured": False, "running": False}, "no hub address"),
            ({"configured": True, "running": False, "restoring": True}, "still restoring"),
            ({"configured": True, "running": False, "restoring": False}, "never started"),
            ({"configured": True, "running": True, "registered": False, "status": "connecting"},
             "never registered"),
            ({"error": {"code": "unauthorized", "message": "m"}}, "hub state call failed"),
        )
        for row, want in cases:
            with self.subTest(want=want):
                why = self.release_hub_failure(row)
                self.assertIn(want, why)
                self.assertNotIn("CMUX_AUTH_CREDENTIALS_FILE", why)

    @_fork_case("AppViewerRun")
    def test_a_dev_viewer_not_signed_in_still_points_at_the_credentials_file(self):
        self.assertIn("CMUX_AUTH_CREDENTIALS_FILE",
                      vs.hub_not_ready({"signed_in": False}, release=False))

    @_fork_case("AppViewerRun")
    def test_host_app_approves_and_names_the_device(self):
        with tempfile.TemporaryDirectory() as tools:
            o = self.orchestrator(tools, "--app-host-app", "/Applications/cmux DEV host.app")
            opened = []
            self.run_leg(o, opened)
        self.assertTrue(any('"always_full"' in c for c in o.host.calls))
        self.assertFalse(any(c.startswith("scutil") for c in o.host.calls))

    def release_host(self, hub):
        """A NIGHTLY host app (--app-host-app): no debug.*; its mac_screen.state hub row is HUB."""
        def answer(cmd):
            argv = shlex.split(cmd)
            if argv[4].startswith("debug."):
                return {"error": {"code": "method_not_found", "message": argv[4]}}
            return {"tabs": [], "hub": hub}
        return answer

    def release_pair_leg(self, host_hub, viewer_hub=None, pane=None):
        """The presented leg between a Release viewer and a Release host app; returns (orchestrator,
        opened connects, the stdout it logged)."""
        with tempfile.TemporaryDirectory() as tools:
            o = self.orchestrator(tools, "--app-host-app", "/Applications/cmux NIGHTLY.app", "--timeout", "1")
            o.HUB_WAIT = 0
            opened = []
            o.viewer = FakeMac("viewer-mac", self.release_viewer(opened, hub_row=viewer_hub, pane=pane))
            o.host = FakeMac("host-mac", self.release_host(host_hub))
            o.rig = lambda req, timeout=30: {"ok": True}
            out = io.StringIO()
            orig, vs.time.sleep = vs.time.sleep, lambda s: None
            try:
                with contextlib.redirect_stdout(out):
                    o.run_presented()
            finally:
                vs.time.sleep = orig
        return o, opened, out.getvalue()

    @_fork_case("AppViewerRun")
    def test_a_host_app_that_does_not_share_fails_before_the_connect_naming_why(self):
        o, opened, _ = self.release_pair_leg({"this_device": "H", "registered": True, "running": True,
                                              "sharing": False, "sharing_state": "needs_grant"})
        self.assertEqual(opened, [])  # no pane opened to a Mac that does not share
        why = o.presented_source["null"]
        self.assertIn("does not share its screen", why)
        self.assertIn("needs_grant", why)

    @_fork_case("AppViewerRun")
    def test_a_viewer_whose_hub_does_not_list_the_host_waits_then_names_it(self):
        viewer = {"running": True, "registered": True, "this_device": "V", "devices": [
            {"id": "X", "name": "other", "online": True, "shared": True}]}
        o, opened, _ = self.release_pair_leg({"this_device": "H", "sharing": True}, viewer_hub=viewer)
        self.assertEqual(opened, [])
        self.assertIn("does not list the host device H", o.presented_source["null"])

    @_fork_case("AppViewerRun")
    def test_a_viewer_missing_the_host_is_asked_to_read_its_list_again(self):
        # Run 49225727267: a running viewer kept a list without the host. A DEV viewer is asked to
        # read it again while waiting; the failure names the list's own state (devices_list_error).
        o = vs.Orchestrator.__new__(vs.Orchestrator)
        o.a = argparse.Namespace(app_host_app=None, app_viewer=APP)
        o.viewer, o.host, o.app_release = "viewer", "host", False
        o.HUB_WAIT, o.HUB_REFRESH_S = 0.3, 0
        calls = []
        rows = [{"devices": [], "devices_listed": True, "devices_list_error": "timeout", "push_count": 3}]

        def app_rpc(mac, app, method, params):
            calls.append(params.get("action"))
            if params.get("action") == "refresh":
                rows[0] = {"devices": [{"id": "H", "online": True, "shared": True}]}
                return {}
            return {"hub": rows[0]} if o.app_release else rows[0]

        o.app_rpc = app_rpc
        o.until = lambda seconds, fn, step: fn() or fn()
        rec = {}
        o.wait_viewable("H", rec)
        self.assertIn("refresh", calls)
        self.assertEqual(rec["viewer_refreshes"], 1)

        rows[0] = {"devices": [], "devices_listed": True, "devices_list_error": "timeout", "push_count": 3}
        o.app_release = True  # a Release viewer has no debug.device_hub: nothing asked, the state is named
        calls.clear()
        with self.assertRaises(RuntimeError) as err:
            o.wait_viewable("H", {})
        self.assertNotIn("refresh", calls)
        self.assertIn('devices_list_error="timeout"', str(err.exception))
        self.assertIn("push_count=3", str(err.exception))

    @_fork_case("AppViewerRun")
    def test_a_pane_without_a_frame_logs_where_its_connect_stopped(self):
        o, opened, out = self.release_pair_leg(
            {"this_device": "H", "sharing": True},
            pane={"phase": "connecting", "has_frame": False, "state": "waiting_for_frame",
                  "connect_stage": "offer_sent", "session_scope": "view", "decode_present_ms": None})
        self.assertEqual(len(opened), 1)
        rec = [json.loads(l) for l in out.splitlines() if l.startswith("{") and '"presented"' in l][-1]
        self.assertFalse(rec["ok"])
        self.assertEqual(rec["host_sharing"], {"sharing": True})
        self.assertEqual(rec["pane"]["state"], "waiting_for_frame")
        self.assertEqual(rec["pane"]["connect_stage"], "offer_sent")
        self.assertIn("showed no frame", rec["error"])
        self.assertNotIn("pass --app-host-app", rec["error"])  # it was passed
        self.assertNotIn("decode_present_ms", rec["pane"])

    @_fork_case("AppViewerRun")
    def test_share_blocker_reads_each_side(self):
        listed = {"devices": [{"id": "H", "online": True, "shared": True}]}
        self.assertIsNone(vs.share_blocker({"sharing": True}, listed, "H"))
        self.assertIsNone(vs.share_blocker({}, listed, "H"))  # an older host row without `sharing`
        self.assertIn("offline", vs.share_blocker({}, {"devices": [{"id": "H", "shared": True}]}, "H"))
        self.assertIn("not shared", vs.share_blocker({}, {"devices": [{"id": "H", "online": True}]}, "H"))
        self.assertIn("does not list", vs.share_blocker({}, {}, "H"))

    @_fork_case("AppViewerRun")
    def test_share_blocker_bounds_the_ids_it_names(self):
        devices = [{"id": f"off-{i:04d}", "online": False} for i in range(2000)]
        devices += [{"id": f"on-{i:02d}", "online": True, "shared": True} for i in range(20)]
        why = vs.share_blocker({}, {"devices": devices}, "H")
        self.assertIn("does not list the host device H", why)
        self.assertIn("2020 devices, 20 online", why)
        self.assertIn("and 8 more", why)
        self.assertNotIn("off-", why)
        self.assertLess(len(why), 600)

    @_fork_case("AppViewerRun")
    def test_ends_keeps_the_head_and_the_tail(self):
        self.assertEqual(vs.ends("short", 400), "short")
        text = "RuntimeError('the host is not viewable" + "x" * 2000 + "the viewer's list: status=ready')"
        cut = vs.ends(text, 400)
        self.assertTrue(cut.startswith("RuntimeError('the host is not viewable"))
        self.assertTrue(cut.endswith("status=ready')"))
        self.assertLess(len(cut), 460)

    @_fork_case("AppViewerRun")
    def test_viewer_list_state_names_the_hub_rows_own_state(self):
        st = vs.viewer_list_state({"status": "ready", "connection": "reconnecting", "last_error": "x", "devices": []})
        self.assertIn('status="ready"', st)
        self.assertIn('connection="reconnecting"', st)
        self.assertNotIn("devices", st)

    @_fork_case("AppViewerRun")
    def test_an_incomplete_observe_leaves_total_at_decode(self):
        with tempfile.TemporaryDirectory() as tools:
            o = self.orchestrator(tools)
            ms, _ = self.run_leg(o, [], observe={"complete": False, "error": "pane obscured"})
        self.assertIsNone(ms)
        b = vs.build_budget({"rows": [breakdown_row()] * 3, "presented": ms,
                             "presented_source": o.presented_source}, None)
        self.assertEqual(rows_named(b)["Total"]["cmux"]["to"], "decoded")
        self.assertEqual(b["presented_source"]["kind"], "app-viewer")
        self.assertIn("null", b["presented_source"])


class PresentedSourceLabel(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is PresentedSourceLabel:
            _ensure_fork_pool()

    @_fork_case("PresentedSourceLabel")
    def test_flags_source_and_no_source(self):
        src = vs.presented_source("presented-flags", pid=1, window=2)
        b = vs.build_budget({"rows": [breakdown_row()], "presented": [50.0], "presented_source": src}, None)
        self.assertEqual(rows_named(b)["Total"]["cmux"]["via"], "presented-flags")
        b = vs.build_budget({"rows": [breakdown_row()]}, None)
        self.assertIn("null", b["presented_source"])
        self.assertNotIn("via", rows_named(b)["Total"]["cmux"])
        self.assertIn("null", b["app_ledger"])
        self.assertIn("null", b["app_timings"])
        with self.assertRaises(ValueError):
            vs.presented_source("bogus")


class ClockRetryTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is ClockRetryTest:
            _ensure_fork_pool()

    def runner(self, outcomes):
        o = vs.Orchestrator.__new__(vs.Orchestrator)
        calls = []

        def once():
            calls.append(1)
            r = outcomes[len(calls) - 1]
            if isinstance(r, Exception):
                raise r
            return r
        o.clock_once = once
        return o, calls

    @_fork_case("ClockRetryTest")
    def test_a_slow_start_is_retried(self):
        o, calls = self.runner([RuntimeError("clock-serve on cmux20 did not start: None"), {"offset_ns": 5}])
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(o.clock(), {"offset_ns": 5})
        self.assertEqual(len(calls), 2)

    @_fork_case("ClockRetryTest")
    def test_every_try_failing_names_each_error(self):
        o, calls = self.runner([RuntimeError("a"), TimeoutError("b"), ValueError("c")])
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(RuntimeError) as e:
            o.clock()
        self.assertEqual(len(calls), vs.Orchestrator.CLOCK_TRIES)
        self.assertIn("RuntimeError: a | TimeoutError: b | ValueError: c", str(e.exception))


class ClipboardTrialTest(unittest.TestCase):
    """The first two-Mac pair, 11-28: a copy-paste trial's samples carry `echo_ns`, not `decoded_ns`,
    and run_cmux read the frame time (KeyError after the warm-up)."""

    @classmethod
    def setUpClass(cls):
        if cls is ClipboardTrialTest:
            _ensure_fork_pool()


    def run_trials(self, cmux_input, sample):
        o = vs.Orchestrator.__new__(vs.Orchestrator)
        o.a = argparse.Namespace(warmup=1, trials=2, fps_trials=0, cmux_input=cmux_input)
        o.synthetic, o.ledgers, o.summaries, o.ff_rows = True, [], [], []
        o.marker = lambda flags: [0, 0]
        o.host_timing = lambda: []
        o.cmux_attempt = lambda origin, mode, snap=None: {
            "ok": True, "first_frame_ms": None, "lost": 0, "sample_times": [dict(sample)]}
        o.breakdown = lambda rec, timing, off: [{"stage": "x"}]
        o.first_frame_breakdown = lambda rec, timing, off: None
        logged = []
        o.log = logged.append
        return o.run_cmux({"offset_ns": 0}), logged

    @_fork_case("ClipboardTrialTest")
    def test_a_copy_paste_trial_reads_its_round_trip(self):
        (firsts, g2g, fps, rows), logged = self.run_trials(
            "clipboard", {"sent_ns": 1_000_000, "echo_ns": 251_000_000})
        self.assertEqual(g2g, [250.0, 250.0])
        self.assertEqual((firsts, fps, rows), ([], [], []))
        self.assertEqual([r.get("trial") for r in logged], [None, 1, 2])
        self.assertTrue(all("sample_times" not in r for r in logged))

    @_fork_case("ClipboardTrialTest")
    def test_a_key_trial_still_reads_the_decoded_frame(self):
        (firsts, g2g, _, rows), _ = self.run_trials(
            "key", {"sent_ns": 1_000_000, "decoded_ns": 41_000_000})
        self.assertEqual(g2g, [40.0, 40.0])
        self.assertEqual(len(rows), 2)


class DriftingClockTest(unittest.TestCase):
    """r12c2 and r12e (2026-11-28): the two Macs' clocks drift apart (up to ~0.3 ms a second), and
    every key trial's cross-host spans read the one offset probed before the legs, so per-press
    down fell below zero (the receipt then dropped the rows) or read 6 ms over the ledger's
    Network row. A pair whose host clock runs 300 ppm fast: up stays 0.3 ms, first_packet 0.3,
    down 0.5 in every trial and press."""

    @classmethod
    def setUpClass(cls):
        if cls is DriftingClockTest:
            _ensure_fork_pool()


    RUN_NS = 5_000_000_000  # host minus viewer at viewer time 0, the run's probe
    PPM = 300
    UP_US, FIRST_US, DOWN_US = 300, 300, 500

    def off_ns(self, viewer_ns):
        return self.RUN_NS + self.PPM * 1e-6 * viewer_ns

    def host_us(self, viewer_ns):
        return (viewer_ns + self.off_ns(viewer_ns)) / 1000.0

    def viewer_ns(self, host_us):
        return (host_us * 1000.0 - self.RUN_NS) / (1 + self.PPM * 1e-6)

    def trial(self, k, presses=30, ledger=True):
        start = k * 6_000_000_000
        samples, timing = [], []
        for i in range(presses):
            sent = start + 300_000_000 + i * 135_000_000
            recv = self.host_us(sent + self.UP_US * 1000)
            capture = recv + 1_100
            frame_sent = capture + 3_000
            timing += [{"recv_us": recv, "inject_us": recv + 100},
                       {"capture_us": capture, "release_us": capture, "encoded_us": capture + 2_000,
                        "sent_us": frame_sent}]
            rx = self.viewer_ns(frame_sent)
            samples.append({"sent_ns": sent, "capture_us": capture,
                            "first_rx_ns": rx + self.FIRST_US * 1000,
                            "complete_ns": rx + self.DOWN_US * 1000,
                            "decoded_ns": rx + self.DOWN_US * 1000 + 1_000_000})
        rec = {"ok": True, "first_frame_ms": 50.0, "lost": 0, "sample_times": samples,
               "first_frame_times": {"start_ns": start}}
        if ledger:
            rec["stage_ledger"] = {"schema": vs.LEDGER_SCHEMA, "offset_us": round(self.off_ns(start) / 1000)}
        return rec, timing

    def run_trials(self, trials):
        o = vs.Orchestrator.__new__(vs.Orchestrator)
        o.a = argparse.Namespace(warmup=0, trials=len(trials), fps_trials=0, cmux_input="key")
        o.synthetic, o.ledgers, o.summaries, o.ff_rows = True, [], [], []
        o.marker = lambda flags: [0, 0]
        it = iter(trials)
        cur = {}

        def attempt(origin, mode, snap=None):
            cur["rec"], cur["timing"] = next(it)
            return cur["rec"]
        o.cmux_attempt = attempt
        o.host_timing = lambda: cur["timing"]
        logged = []
        o.log = logged.append
        _, _, _, rows = o.run_cmux({"offset_ns": self.RUN_NS})
        return rows, logged

    def assertSpans(self, rows, n):
        self.assertEqual(len(rows), n)
        for r in rows:
            self.assertAlmostEqual(r["up"], self.UP_US / 1000, delta=0.02)
            self.assertAlmostEqual(r["first_packet"], self.FIRST_US / 1000, delta=0.02)
            self.assertAlmostEqual(r["down"], self.DOWN_US / 1000, delta=0.02)

    @_fork_case("DriftingClockTest")
    def test_the_run_offset_alone_reads_the_drift_into_down(self):
        rec, timing = self.trial(3)
        rows = vs.Orchestrator.__new__(vs.Orchestrator).breakdown(rec, timing, self.RUN_NS)
        self.assertLess(min(r["down"] for r in rows), -4.0)  # the fixture drifts: the old reading

    @_fork_case("DriftingClockTest")
    def test_every_trial_and_press_reads_its_own_clock(self):
        rows, logged = self.run_trials([self.trial(k) for k in range(1, 5)])
        self.assertSpans(rows, 4 * 30)
        self.assertEqual([r["trial"] for r in logged], [1, 2, 3, 4])
        clocks = [r["breakdown_clock"] for r in logged]
        self.assertEqual([c["source"] for c in clocks], ["interpolated"] * 3 + ["extrapolated"])
        for c in clocks:
            self.assertAlmostEqual(c["drift_ppm"], self.PPM, delta=1)
        self.assertTrue(all("sample_times" not in r for r in logged))

    @_fork_case("DriftingClockTest")
    def test_one_trial_reads_its_own_offset_flat(self):
        rows, logged = self.run_trials([self.trial(2, presses=3)])
        self.assertEqual(logged[0]["breakdown_clock"]["source"], "stage_ledger")
        self.assertAlmostEqual(logged[0]["breakdown_clock"]["minus_run_ms"], 3.6, delta=0.01)
        for r in rows:  # within 300 ppm x 0.6 s of the session start
            self.assertAlmostEqual(r["down"], self.DOWN_US / 1000, delta=0.2)

    @_fork_case("DriftingClockTest")
    def test_a_failed_trial_keeps_its_place_and_an_older_bench_reads_the_run_offset(self):
        failed = ({"ok": False, "error": "x"}, [])
        rows, logged = self.run_trials([self.trial(1), failed, self.trial(3), self.trial(4, ledger=False)])
        self.assertEqual([r["trial"] for r in logged], [1, 2, 3, 4])
        self.assertEqual([r.get("breakdown_clock", {}).get("source") for r in logged],
                         ["interpolated", None, "extrapolated", "run"])
        self.assertSpans(rows[:60], 60)

    @_fork_case("DriftingClockTest")
    def test_a_slope_no_clock_has_is_not_read(self):
        a = self.trial(1)[0]
        c = vs.trial_clock(a, {"offset_ns": self.RUN_NS}, nxt=(a["first_frame_times"]["start_ns"] + 10**9,
                                                               self.RUN_NS + 10**7))
        self.assertEqual((c["source"], c["drift_ppm"]), ("stage_ledger", 0.0))


class HostTestLossTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is HostTestLossTest:
            _ensure_fork_pool()

    def orchestrator(self, pct):
        o = vs.Orchestrator.__new__(vs.Orchestrator)
        o.host_test_loss = pct
        o.host_args, o.viewer_args, o.host_argv, o.out = [], [], [], None
        o.host_env = {}
        o.root = "/r"
        o.a = argparse.Namespace(synthetic_size=None, synthetic_scene=None, link_bind=None)
        return o

    @_fork_case("HostTestLossTest")
    def test_the_value_is_checked(self):
        self.assertEqual(vs.test_loss_pct(1.0), "1")
        self.assertEqual(vs.test_loss_pct("0.5"), "0.5")
        for bad in (0, -1, 100.5, "x"):
            with self.assertRaises(ValueError):
                vs.test_loss_pct(bad)

    @_fork_case("HostTestLossTest")
    def test_the_flag_parses(self):
        a = vs.build_parser().parse_args(run_argv("--host-test-loss", "1"))
        self.assertEqual(a.host_test_loss, 1.0)
        self.assertIsNone(vs.build_parser().parse_args(run_argv()).host_test_loss)

    @_fork_case("HostTestLossTest")
    def test_synthetic_serve_sets_the_env(self):
        self.assertIn("CMUX_RD_TEST_LOSS_PCT=1 ", self.orchestrator("1").synthetic_serve("fps"))
        self.assertNotIn("CMUX_RD_TEST_LOSS_PCT", self.orchestrator(None).synthetic_serve("fps"))

    @_fork_case("HostTestLossTest")
    def test_rows_record_it_only_when_set(self):
        for pct, want in (("1", {"host_test_loss_pct": 1.0}), (None, {})):
            o = self.orchestrator(pct)
            with contextlib.redirect_stdout(io.StringIO()) as out:
                o.log({"mode": "fps"})
            row = json.loads(out.getvalue())
            self.assertEqual({k: v for k, v in row.items() if k == "host_test_loss_pct"}, want)


class HostEnvTest(unittest.TestCase):
    """`run --host-env`: only cmux-rd-host's measurement switches, checked, on the host's serve."""

    @classmethod
    def setUpClass(cls):
        if cls is HostEnvTest:
            _ensure_fork_pool()


    def orchestrator(self, env):
        o = HostTestLossTest().orchestrator(None)
        o.host_env = env
        return o

    @_fork_case("HostEnvTest")
    def test_the_names_and_values_are_checked(self):
        self.assertEqual(vs.checked_env(["CMUX_RD_SCK_QUEUE_DEPTH=5", "CMUX_RD_MAC_MAX_REFRESH=1"]),
                         {"CMUX_RD_SCK_QUEUE_DEPTH": "5", "CMUX_RD_MAC_MAX_REFRESH": "1"})
        self.assertEqual(vs.checked_env(None), {})
        for bad in (["PATH=/tmp"], ["CMUX_RD_SCK_QUEUE_DEPTH=9"], ["CMUX_RD_SCK_QUEUE_DEPTH"],
                    ["CMUX_RD_MAC_MAX_REFRESH=1; rm -rf ~"],
                    ["CMUX_RD_SCK_QUEUE_DEPTH=4", "CMUX_RD_SCK_QUEUE_DEPTH=5"]):
            with self.assertRaises(ValueError):
                vs.checked_env(bad)

    @_fork_case("HostEnvTest")
    def test_the_flag_parses(self):
        a = vs.build_parser().parse_args(run_argv("--host-env", "CMUX_RD_SCK_QUEUE_DEPTH=5"))
        self.assertEqual(a.host_env, ["CMUX_RD_SCK_QUEUE_DEPTH=5"])
        self.assertIsNone(vs.build_parser().parse_args(run_argv()).host_env)

    @_fork_case("HostEnvTest")
    def test_synthetic_serve_sets_it(self):
        cmd = self.orchestrator({"CMUX_RD_SCK_QUEUE_DEPTH": "5"}).synthetic_serve("key")
        self.assertIn("CMUX_RD_SCK_QUEUE_DEPTH=5 ", cmd)
        self.assertNotIn("CMUX_RD_SCK_QUEUE_DEPTH", self.orchestrator({}).synthetic_serve("key"))

    @_fork_case("HostEnvTest")
    def test_rows_record_it_only_when_set(self):
        for env, want in (({"CMUX_RD_MAC_MAX_REFRESH": "1"}, {"host_env": {"CMUX_RD_MAC_MAX_REFRESH": "1"}}),
                          ({}, {})):
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.orchestrator(env).log({"mode": "fps"})
            row = json.loads(out.getvalue())
            self.assertEqual({k: v for k, v in row.items() if k == "host_env"}, want)


class RemoteRunStdin(unittest.TestCase):
    """Remote.run with no input gives the remote command /dev/null, not the orchestrator's stdin."""

    @classmethod
    def setUpClass(cls):
        if cls is RemoteRunStdin:
            _ensure_fork_pool()


    @_fork_case("RemoteRunStdin")
    def test_no_input_reads_dev_null(self):
        r = vs.Remote("here", "local")
        r_fd, w_fd = os.pipe()  # an open stdin that never ends: inherited, `cat` would block
        saved = os.dup(0)
        try:
            os.dup2(r_fd, 0)
            self.assertEqual(r.run("cat; echo done", timeout=10), "done\n")
        finally:
            os.dup2(saved, 0)
            for fd in (saved, r_fd, w_fd):
                os.close(fd)

    @_fork_case("RemoteRunStdin")
    def test_input_is_still_passed(self):
        self.assertEqual(vs.Remote("here", "local").run("cat", timeout=10, stdin="hi"), "hi")


class PeerRoute(unittest.TestCase):
    """--via peer: the orchestrating Mac drives the other Mac of a pair job through its peer-serve."""

    @classmethod
    def setUpClass(cls):
        if cls is PeerRoute:
            _ensure_fork_pool()


    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.mkdtemp()
        self.token = "ab" * 32
        self.token_file = os.path.join(self.tmp, "token")
        with open(self.token_file, "w") as f:
            f.write(self.token + "\n")
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]
        args = argparse.Namespace(bind="127.0.0.1", port=self.port, token_file=self.token_file, hold_s=60)
        self.server = vs.threading.Thread(target=vs.cmd_peer_serve, args=(args,), daemon=True)
        with contextlib.redirect_stdout(io.StringIO()):
            self.server.start()
            vs.time.sleep(0.3)
        self.url = f"http://127.0.0.1:{self.port}"

    def tearDown(self):
        if not hasattr(self, "url"):
            return
        vs.PeerRemote("mac", self.url, self.token).done()
        self.server.join(10)

    @_fork_case("PeerRoute")
    def test_run_returns_stdout_and_passes_stdin(self):
        r = vs.PeerRemote("mac", self.url, self.token)
        self.assertEqual(r.run("echo hi"), "hi\n")
        self.assertEqual(r.run("cat", stdin="in"), "in")

    @_fork_case("PeerRoute")
    def test_a_failed_command_raises_with_its_status(self):
        with self.assertRaisesRegex(RuntimeError, "exit 3"):
            vs.PeerRemote("mac", self.url, self.token).run("echo no >&2; exit 3")

    @_fork_case("PeerRoute")
    def test_a_wrong_token_is_refused(self):
        with self.assertRaisesRegex(RuntimeError, "HTTP 403"):
            vs.PeerRemote("mac", self.url, "cd" * 32).run("echo hi")

    @_fork_case("PeerRoute")
    def test_put_and_popen_go_through_it(self):
        r = vs.PeerRemote("mac", self.url, self.token)
        src = os.path.join(self.tmp, "blob")
        with open(src, "wb") as f:
            f.write(os.urandom(300_000))
        dst = os.path.join(self.tmp, "out", "blob")
        r.put(src, dst)
        with open(src, "rb") as a, open(dst, "rb") as b:
            self.assertEqual(a.read(), b.read())
        if not os.path.exists("/usr/bin/python3"):
            return
        p = r.popen("read a; echo got:$a")
        p.stdin.write("x\n")
        p.stdin.close()
        self.assertEqual(p.wait(timeout=30), 0)
        self.assertEqual(p.lines.get(timeout=5), "got:x\n")

    @_fork_case("PeerRoute")
    def test_clients_private_and_pinned(self):
        self.assertTrue(vs.peer_client_ok("172.20.21.5", None))
        self.assertTrue(vs.peer_client_ok("127.0.0.1", None))
        self.assertFalse(vs.peer_client_ok("8.8.8.8", None))
        self.assertFalse(vs.peer_client_ok("172.20.21.6", "172.20.21.5"))
        self.assertTrue(vs.peer_client_ok("172.20.21.5", "172.20.21.5"))

    @_fork_case("PeerRoute")
    def test_local_mac_runs_here_and_the_other_end_over_peer(self):
        args = vs.build_parser().parse_args(run_argv("--via", "peer", "--local-mac", "cmux17",
                                                     "--peer-url", self.url, "--peer-token-file", self.token_file))
        o = vs.Orchestrator(args)
        self.assertEqual((type(o.viewer), o.viewer.via), (vs.Remote, "local"))
        self.assertIsInstance(o.host, vs.PeerRemote)

    @_fork_case("PeerRoute")
    def test_peer_needs_its_url_and_token(self):
        args = vs.build_parser().parse_args(run_argv("--via", "peer"))
        with self.assertRaises(SystemExit):
            vs.Orchestrator(args)


class LocalMac(unittest.TestCase):
    """--local-mac NAME: that end runs here, the other end over --via (a job on one Mac of the pair)."""

    @classmethod
    def setUpClass(cls):
        if cls is LocalMac:
            _ensure_fork_pool()


    def orchestrator(self, *extra):
        a = vs.build_parser().parse_args(["run", "--host", "cmux20", "--viewer", "cmux17", "--host-ip", "10.0.0.2",
                                          "--via", "ssh", *extra])
        return vs.Orchestrator(a)

    @_fork_case("LocalMac")
    def test_host_local_viewer_over_ssh(self):
        o = self.orchestrator("--local-mac", "cmux20")
        self.assertEqual(o.host.argv("true"), ["/bin/bash", "-c", "true"])
        self.assertEqual(o.viewer.argv("true"), ["ssh", "-o", "BatchMode=yes", "cmux17", "true"])

    @_fork_case("LocalMac")
    def test_without_it_both_over_via(self):
        o = self.orchestrator()
        self.assertEqual(o.host.argv("true")[0], "ssh")
        self.assertEqual(o.viewer.argv("true")[0], "ssh")


class MarkerPresent(unittest.TestCase):
    """--marker-present metal: every marker launch gets --metal (cmux and apple legs alike), the rig
    passes it on, and each row says so; appkit, the default, leaves flags and rows as they were."""

    @classmethod
    def setUpClass(cls):
        if cls is MarkerPresent:
            _ensure_fork_pool()


    def orchestrator(self, *extra):
        a = vs.build_parser().parse_args(["run", "--host", "cmux20", "--viewer", "cmux17", "--host-ip", "10.0.0.2",
                                          "--via", "ssh", *extra])
        return vs.Orchestrator(a)

    def rows(self, o):
        out = io.StringIO()
        o.out = None
        with contextlib.redirect_stdout(out):
            o.log({"stack": "cmux"})
        return json.loads(out.getvalue())

    @_fork_case("MarkerPresent")
    def test_metal_adds_the_flag_and_records_it(self):
        o = self.orchestrator("--marker-present", "metal")
        self.assertEqual(o.marker_flags(["--tick", "--motion"]), ["--tick", "--motion", "--metal"])
        self.assertEqual(o.marker_flags([]), ["--metal"])
        self.assertIn("--metal", vs.MARKER_FLAGS)
        self.assertEqual(self.rows(o)["marker_present"], "metal")

    @_fork_case("MarkerPresent")
    def test_appkit_is_the_default_and_unchanged(self):
        o = self.orchestrator()
        self.assertEqual(o.marker_flags(["--verbose"]), ["--verbose"])
        self.assertNotIn("marker_present", self.rows(o))


class ClockProbeDeadline(unittest.TestCase):
    """A clock probe at a silent-but-for-one-reply peer stops at --max-seconds, not after count misses."""

    @classmethod
    def setUpClass(cls):
        if cls is ClockProbeDeadline:
            _ensure_fork_pool()


    @_fork_case("ClockProbeDeadline")
    def test_probe_stops_at_its_deadline(self):
        import threading
        import time
        srv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        srv.bind(("127.0.0.1", 0))
        port = srv.getsockname()[1]

        def answer_once():  # one reply, then a lossy link drops everything
            data, peer = srv.recvfrom(64)
            srv.sendto(data[:8] + (0).to_bytes(8, "big"), peer)
        t = threading.Thread(target=answer_once, daemon=True)
        t.start()
        args = argparse.Namespace(addr=f"127.0.0.1:{port}", count=200, gap_ms=0, max_seconds=1.5)
        out = io.StringIO()
        t0 = time.time()
        try:
            with contextlib.redirect_stdout(out):
                vs.cmd_clock_probe(args)
        finally:
            srv.close()
        self.assertLess(time.time() - t0, 3.0)
        self.assertEqual(json.loads(out.getvalue())["replies"], 1)



class ClockOverPeerTcp(unittest.TestCase):
    """A fleet pair job's clock: clock-serve --tcp on the viewer, the probe from the host, over the
    path the host's peer-serve calls use (2026-11-27: the UDP probe from the viewer got Errno 65 to
    the host's LAN address and no answer over the tailnet)."""

    @classmethod
    def setUpClass(cls):
        if cls is ClockOverPeerTcp:
            _ensure_fork_pool()


    @_fork_case("ClockOverPeerTcp")
    def test_tcp_serve_and_probe_round_trip_on_loopback(self):
        import subprocess
        here = os.path.dirname(os.path.abspath(__file__))
        srv = subprocess.Popen([sys.executable, "-I", os.path.join(here, "screen-share-vs.py"), "clock-serve",
                                "--tcp", "--bind", "127.0.0.1", "--port", "0", "--seconds", "20"],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        try:
            port = json.loads(srv.stdout.readline())["listening"]
            args = argparse.Namespace(addr=f"127.0.0.1:{port}", count=20, gap_ms=0, max_seconds=5, tcp=True)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                vs.cmd_clock_probe(args)
            r = json.loads(out.getvalue())
            self.assertEqual(r["replies"], 20)
            # One Mac, one monotonic clock: the offset is about zero.
            self.assertLess(abs(r["offset_ns"]), 50_000_000)
        finally:
            srv.stdin.close()
            srv.wait(10)

    @_fork_case("ClockOverPeerTcp")
    def test_a_tcp_probe_with_nothing_listening_says_so(self):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
        s.close()
        args = argparse.Namespace(addr=f"127.0.0.1:{port}", count=5, gap_ms=0, max_seconds=2, tcp=True)
        out = io.StringIO()
        with self.assertRaises(SystemExit), contextlib.redirect_stdout(out):
            vs.cmd_clock_probe(args)
        self.assertIn("clock connect", out.getvalue())

    def orchestrator(self, viewer, host):
        import types
        me = types.SimpleNamespace(a=types.SimpleNamespace(viewer="cmux20", host="mini", host_ip="172.20.21.199",
                                                           clock_count=5),
                                   py="python3", me="screen-share-vs.py", viewer=viewer, host=host)
        me.clock_over_peer = lambda: vs.Orchestrator.clock_over_peer(me)
        me.clock_once_tcp = lambda: vs.Orchestrator.clock_once_tcp(me)
        me.viewer_lan_ip = lambda: vs.Orchestrator.viewer_lan_ip(me)
        return me

    @_fork_case("ClockOverPeerTcp")
    def test_a_pair_job_probes_the_viewer_over_tcp_and_flips_the_sign(self):
        import queue
        import types
        srv = types.SimpleNamespace(lines=queue.Queue(), terminate=lambda: None)
        srv.lines.put('{"listening": 4555, "tcp": true}')
        viewer = vs.PeerRemote.__new__(vs.PeerRemote)
        viewer.url, viewer.name = "http://172.20.21.250:4181", "cmux20"
        seen = {}
        viewer.popen = lambda cmd: seen.setdefault("serve", cmd) and srv

        def host_run(cmd, timeout=120):
            seen["probe"] = cmd
            return '{"offset_ns": 7000, "rtt_min_ms": 0.4, "replies": 5}\n'
        host = types.SimpleNamespace(via="local", run=host_run)
        me = self.orchestrator(viewer, host)
        self.assertTrue(me.clock_over_peer())
        r = vs.Orchestrator.clock_once(me)
        self.assertIn("clock-serve --tcp --bind 172.20.21.250", seen["serve"])
        self.assertIn("clock-probe --tcp --addr 172.20.21.250:4555", seen["probe"])
        self.assertEqual(r["offset_ns"], -7000)
        self.assertEqual(r["path"], "tcp host->viewer")

    @_fork_case("ClockOverPeerTcp")
    def test_a_non_pair_run_keeps_the_udp_probe(self):
        import types
        me = self.orchestrator(types.SimpleNamespace(), types.SimpleNamespace(via="reach"))
        self.assertFalse(me.clock_over_peer())


class RigMarkerWait(unittest.TestCase):
    """The rig's `marker` reply (wait_marker): an empty marker.log says how the marker ended."""

    @classmethod
    def setUpClass(cls):
        if cls is RigMarkerWait:
            _ensure_fork_pool()


    class Proc:
        def __init__(self, code):
            self.code = code

        def poll(self):
            return self.code

    def log_with(self, text):
        d = tempfile.mkdtemp()
        path = os.path.join(d, "marker.log")
        with open(path, "w") as f:
            f.write(text)
        return path

    @_fork_case("RigMarkerWait")
    def test_origin_click_point_and_geometry(self):
        log = self.log_with("marker: starting pid 7\nmarker-origin 0,50 click-at 704,66\n"
                            "marker: stream width 3840.0 px, cell 32.0 pt, display (1920.0, 1080.0)\n")
        reply = vs.wait_marker(self.Proc(None), log, seconds=1)
        self.assertEqual(reply["origin"], [0, 50])
        self.assertEqual(reply["at"], [704, 66])
        self.assertIn("stream width", reply["geometry"])

    @_fork_case("RigMarkerWait")
    def test_a_silent_trap_reads_as_the_signal_not_nothing(self):
        log = self.log_with("")
        start = vs.time.time()
        reply = vs.wait_marker(self.Proc(-5), log, seconds=10)
        self.assertLess(vs.time.time() - start, 1, "a dead marker is not waited out")
        self.assertFalse(reply["ok"])
        self.assertIn("killed by SIGTRAP", reply["error"])
        self.assertEqual(reply["exit"], -5)

    @_fork_case("RigMarkerWait")
    def test_a_refusal_keeps_its_last_line(self):
        log = self.log_with("marker: no display (NSScreen.screens is empty: ...)\n")
        reply = vs.wait_marker(self.Proc(3), log, seconds=10)
        self.assertIn("exit 3", reply["error"])
        self.assertIn("no display", reply["log"])

    @_fork_case("RigMarkerWait")
    def test_a_hang_says_still_running(self):
        log = self.log_with("marker: starting pid 7\n")
        reply = vs.wait_marker(self.Proc(None), log, seconds=0.1, step=0.02)
        self.assertIn("still running after 0.1 s", reply["error"])


class LocalnetProbe(unittest.TestCase):
    """macOS Local Network privacy refuses a launchd step's UDP to the LAN at once (Errno 65); the
    pair job checks both Macs before any leg instead of failing every leg the same way."""

    @classmethod
    def setUpClass(cls):
        if cls is LocalnetProbe:
            _ensure_fork_pool()


    def sock(self, err=None):
        sent = []

        class S:
            def __init__(self, *a):
                pass

            def sendto(self, data, addr):
                if err:
                    raise err
                sent.append(addr)

            def close(self):
                pass
        return S, sent

    @_fork_case("LocalnetProbe")
    def test_ehostunreach_is_denied_and_names_the_fix(self):
        import errno
        factory, _ = self.sock(OSError(errno.EHOSTUNREACH, "No route to host"))
        r = vs.localnet_probe("172.20.21.199", sock_factory=factory)
        self.assertEqual(r["localnet"], "denied")
        self.assertIn("CmuxScreenEvalLauncher", r["fix"])

    @_fork_case("LocalnetProbe")
    def test_a_send_that_goes_out_is_ok(self):
        factory, sent = self.sock()
        self.assertEqual(vs.localnet_probe("172.20.21.199", sock_factory=factory),
                         {"localnet": "ok", "to": "172.20.21.199"})
        self.assertEqual(sent[0], ("172.20.21.199", 9))

    @_fork_case("LocalnetProbe")
    def test_another_error_is_unknown_not_denied(self):
        import errno
        factory, _ = self.sock(OSError(errno.ENETDOWN, "Network is down"))
        self.assertEqual(vs.localnet_probe("172.20.21.199", sock_factory=factory)["localnet"], "unknown")

    def check(self, viewer_reply, host_reply):
        import types
        logged = []
        viewer = types.SimpleNamespace(url="http://172.20.21.250:4181", run=lambda cmd, timeout=0: viewer_reply)
        me = types.SimpleNamespace(a=types.SimpleNamespace(viewer="v", host="h", host_ip="172.20.21.199"),
                                   py="python3", me="screen-share-vs.py", viewer=viewer, synthetic=False,
                                   log=logged.append, rig=lambda req: {"ok": True, "localnet": host_reply})
        me.viewer_lan_ip = lambda: vs.Orchestrator.viewer_lan_ip(me)
        vs.Orchestrator.localnet_check(me)
        return logged

    @_fork_case("LocalnetProbe")
    def test_a_denied_viewer_stops_the_run_before_any_leg(self):
        denied = json.dumps({"localnet": "denied", "to": "172.20.21.199"})
        with self.assertRaises(SystemExit) as cm:
            self.check(denied, {"localnet": "ok"})
        self.assertIn("viewer Mac (v)", str(cm.exception))
        self.assertIn("Local Network", str(cm.exception))

    @_fork_case("LocalnetProbe")
    def test_both_ok_logs_and_goes_on(self):
        logged = self.check(json.dumps({"localnet": "ok"}), {"localnet": "ok"})
        self.assertEqual(logged[0]["localnet"]["viewer"]["localnet"], "ok")
        self.assertEqual(logged[0]["localnet"]["host"]["localnet"], "ok")

    @_fork_case("LocalnetProbe")
    def test_an_older_peer_without_the_probe_is_unknown_not_a_stop(self):
        me_viewer_err = "not json"
        logged = self.check(me_viewer_err, {"localnet": "ok"})
        self.assertEqual(logged[0]["localnet"]["viewer"]["localnet"], "unknown")


class ClipboardLeg(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is ClipboardLeg:
            _ensure_fork_pool()

    @_fork_case("ClipboardLeg")
    def test_clip_echo_answers_each_probe_once_and_never_its_own_echo(self):
        board, writes = ["cmux-vs-clip-41-abc-0"], []

        def write(text):
            writes.append(text)
            board[0] = text

        last = vs.clip_echo_step(lambda: board[0], write, None)
        self.assertEqual(writes, ["ack:cmux-vs-clip-41-abc-0"])
        # The echo itself, then the same text again: nothing more.
        last = vs.clip_echo_step(lambda: board[0], write, last)
        last = vs.clip_echo_step(lambda: board[0], write, last)
        self.assertEqual(len(writes), 1)
        # A person's own copy is left alone; the next probe is answered.
        board[0] = "hello"
        last = vs.clip_echo_step(lambda: board[0], write, last)
        board[0] = "cmux-vs-clip-41-abc-1"
        vs.clip_echo_step(lambda: board[0], write, last)
        self.assertEqual(writes[-1], "ack:cmux-vs-clip-41-abc-1")
        self.assertEqual(len(writes), 2)
        # An unreadable pasteboard does nothing.
        self.assertIsNone(vs.clip_echo_step(lambda: None, write, "x"))

    @_fork_case("ClipboardLeg")
    def test_bench_input_clipboard_takes_no_aim(self):
        self.assertEqual(vs.bench_input("clipboard", 30, (10, 20)), "--input clipboard --samples 30")


class PeerServeFirstContact(unittest.TestCase):
    """2026-11-27: six pair halves served `peer-serve: listening ... for 3600 s`, no host ever dialed, and each
    held an exclusive Mac until the controller's 45 min silent limit. peer-serve now gives up (exit 3) when no
    accepted request arrives in --first-contact-s, and a contacted serve keeps its hold."""

    @classmethod
    def setUpClass(cls):
        if cls is PeerServeFirstContact:
            _ensure_fork_pool()


    def serve(self, first_contact_s, poke=None):
        token = "ab" * 32
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "token")
            with open(path, "w") as f:
                f.write(token + "\n")
            s = socket.socket()
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
            s.close()
            args = argparse.Namespace(bind="127.0.0.1", port=port, token_file=path, hold_s=30,
                                      first_contact_s=first_contact_s)
            if poke:
                threading.Thread(target=poke, args=(port, token), daemon=True).start()
            orig = vs.localnet_probe
            vs.localnet_probe = lambda *a, **k: {}
            try:
                with contextlib.redirect_stdout(io.StringIO()) as out:
                    try:
                        vs.cmd_peer_serve(args)
                        code = 0
                    except SystemExit as e:
                        code = e.code
            finally:
                vs.localnet_probe = orig
            return code, out.getvalue()

    @_fork_case("PeerServeFirstContact")
    def test_no_contact_gives_up(self):
        code, out = self.serve(1)
        self.assertEqual(code, 3)
        self.assertIn("no peer connected in 1 s", out)

    @_fork_case("PeerServeFirstContact")
    def test_contact_keeps_serving_until_done(self):
        import time
        import urllib.request

        def poke(port, token):
            url = f"http://127.0.0.1:{port}"
            for _ in range(50):
                try:
                    urllib.request.urlopen(urllib.request.Request(url + "/run", method="POST",
                        headers={"X-Eval-Token": token}, data=json.dumps({"cmd": "true"}).encode()), timeout=5)
                    break
                except OSError:
                    time.sleep(0.1)
            time.sleep(2.5)  # past the 1 s first-contact bound: contacted, so it keeps serving
            urllib.request.urlopen(urllib.request.Request(url + "/done", method="POST",
                headers={"X-Eval-Token": token}, data=b"{}"), timeout=5)
        code, out = self.serve(1, poke)
        self.assertEqual(code, 0)
        self.assertIn("peer-serve: done from 127.0.0.1", out)



class HostEnv(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is HostEnv:
            _ensure_fork_pool()

    @_fork_case("HostEnv")
    def test_power_hint_is_allowed_as_0_or_1(self):
        self.assertEqual(vs.checked_env(["CMUX_RD_VT_POWER_EFFICIENT=0"]), {"CMUX_RD_VT_POWER_EFFICIENT": "0"})
        self.assertEqual(vs.checked_env(["CMUX_RD_VT_POWER_EFFICIENT=1"]), {"CMUX_RD_VT_POWER_EFFICIENT": "1"})
        with self.assertRaises(ValueError):
            vs.checked_env(["CMUX_RD_VT_POWER_EFFICIENT=2"])

    @_fork_case("HostEnv")
    def test_other_names_are_refused(self):
        with self.assertRaises(ValueError):
            vs.checked_env(["CMUX_RD_TIMING_LOG=/tmp/x"])

    @_fork_case("HostEnv")
    def test_ultra_max_qp_speed_and_quality_are_allowed(self):
        for ok in ("CMUX_RD_VT_ULTRA_MAX_QP=8", "CMUX_RD_VT_ULTRA_SPEED=0", "CMUX_RD_VT_ULTRA_QUALITY=1.0",
                   "CMUX_RD_VT_ULTRA_QUALITY=0.75"):
            k, v = ok.split("=")
            self.assertEqual(vs.checked_env([ok]), {k: v})
        for bad in ("CMUX_RD_VT_ULTRA_MAX_QP=0", "CMUX_RD_VT_ULTRA_SPEED=2", "CMUX_RD_VT_ULTRA_QUALITY=1.5",
                    "CMUX_RD_VT_ULTRA_QUALITY=x"):
            with self.assertRaises(ValueError):
                vs.checked_env([bad])

    @_fork_case("HostEnv")
    def test_ultra_spend_is_allowed(self):
        self.assertEqual(vs.checked_env(["CMUX_RD_VT_ULTRA_SPEND=off"]), {"CMUX_RD_VT_ULTRA_SPEND": "off"})
        with self.assertRaises(ValueError):
            vs.checked_env(["CMUX_RD_VT_ULTRA_SPEND=0"])

    @_fork_case("HostEnv")
    def test_ultra_guard_and_min_qp_are_allowed(self):
        self.assertEqual(vs.checked_env(["CMUX_RD_VT_ULTRA_GUARD=off"]), {"CMUX_RD_VT_ULTRA_GUARD": "off"})
        self.assertEqual(vs.checked_env(["CMUX_RD_VT_ULTRA_MIN_QP=51"]), {"CMUX_RD_VT_ULTRA_MIN_QP": "51"})
        for bad in ("CMUX_RD_VT_ULTRA_GUARD=1", "CMUX_RD_VT_ULTRA_MIN_QP=52", "CMUX_RD_VT_ULTRA_MIN_QP=0"):
            with self.assertRaises(ValueError):
                vs.checked_env([bad])

    @_fork_case("HostEnv")
    def test_every_host_env_the_pair_script_passes_is_allowed(self):
        # The pair script and this allowlist are edited apart: a name in one and not the other only
        # failed on a fleet Mac, after the build (ultra-guard, 2026-12-09).
        root = os.path.dirname(os.path.abspath(__file__))
        while root != "/" and not os.path.exists(os.path.join(root, "scripts/measure/screen-share-vs-pair.sh")):
            root = os.path.dirname(root)
        pair = os.path.join(root, "scripts/measure/screen-share-vs-pair.sh")
        if not os.path.exists(pair):
            self.skipTest("screen-share-vs-pair.sh not in this checkout")
        names = set(re.findall(r'--host-env "?(CMUX_[A-Z0-9_]+)=', open(pair).read()))
        self.assertTrue(names)
        self.assertEqual(sorted(names - set(vs.HOST_ENV)), [])


class ReachAdmissionTest(unittest.TestCase):
    """A plain reach call's bound adds the driver host's fan-out admission (REACH_ADMIT_S): on 2026-11-29
    every clock probe of the rate leg, parked behind its own clock-serve on the driver host, timed out at 80 s."""

    @classmethod
    def setUpClass(cls):
        if cls is ReachAdmissionTest:
            _ensure_fork_pool()


    @_fork_case("ReachAdmissionTest")
    def test_reach_run_bound_adds_admission(self):
        seen = {}

        def fake_run(argv, **kw):
            seen["timeout"] = kw["timeout"]
            return argparse.Namespace(returncode=0, stdout="ok\n", stderr="")

        real = vs.subprocess.run
        vs.subprocess.run = fake_run
        try:
            vs.Remote("cmux17", "reach").run("true", timeout=80)
            self.assertEqual(seen["timeout"], 80 + vs.REACH_ADMIT_S)
            vs.Remote("cmux17", "ssh").run("true", timeout=80)
            self.assertEqual(seen["timeout"], 80)
            self.assertEqual(vs.SpoolRemote("cmux17").admit_s, 0)
        finally:
            vs.subprocess.run = real

    @_fork_case("ReachAdmissionTest")
    def test_readline_admission_only_before_first_line(self):
        import queue
        import time
        proc = argparse.Namespace(lines=queue.Queue(), admit_s=0.4)
        threading.Timer(0.2, proc.lines.put, ("first\n",)).start()
        # The deadline is already past: only the admission wait lets the first line in.
        self.assertEqual(vs.readline(proc, time.time() - 0.01), "first\n")
        started = time.time()
        self.assertIsNone(vs.readline(proc, time.time() + 0.05))
        self.assertLess(time.time() - started, 0.3)


_FORK_CLASSES.update({"BudgetTable": BudgetTable, "Compare": Compare, "FrameScore": FrameScore, "RfbLeg": RfbLeg, "RfbViewerLeg": RfbViewerLeg, "TailnetHostIpTests": TailnetHostIpTests, "ClockServeStartFailure": ClockServeStartFailure, "RootQuoting": RootQuoting, "BudgetInputTests": BudgetInputTests, "SpoolTests": SpoolTests, "AppViewerArgs": AppViewerArgs, "AppViewerHelpers": AppViewerHelpers, "AppViewerRun": AppViewerRun, "PresentedSourceLabel": PresentedSourceLabel, "ClockRetryTest": ClockRetryTest, "ClipboardTrialTest": ClipboardTrialTest, "DriftingClockTest": DriftingClockTest, "HostTestLossTest": HostTestLossTest, "HostEnvTest": HostEnvTest, "RemoteRunStdin": RemoteRunStdin, "PeerRoute": PeerRoute, "LocalMac": LocalMac, "MarkerPresent": MarkerPresent, "ClockProbeDeadline": ClockProbeDeadline, "ClockOverPeerTcp": ClockOverPeerTcp, "RigMarkerWait": RigMarkerWait, "LocalnetProbe": LocalnetProbe, "ClipboardLeg": ClipboardLeg, "PeerServeFirstContact": PeerServeFirstContact, "HostEnv": HostEnv, "ReachAdmissionTest": ReachAdmissionTest})


if __name__ == "__main__":
    unittest.main()


class RemotePutVerifiesSizeTest(unittest.TestCase):
    """The relay once dropped stdin (12-11): the harness landed as a 0-byte file and the run died
    later in the clock probe. put lands a copy only at its full size and retries a short one."""


    def put_with(self, drop_first):
        vs = load_vs()
        r = vs.Remote("local-mac", "local")
        calls = []
        real = r.argv

        def argv(cmd):
            calls.append(cmd)
            if len(calls) <= drop_first:
                return ["/bin/bash", "-c", f"exec < /dev/null; {cmd}"]
            return real(cmd)
        r.argv = argv
        vs.time.sleep = lambda s: None
        with tempfile.TemporaryDirectory() as d:
            src, dst = os.path.join(d, "src.py"), os.path.join(d, "sub", "dst.py")
            with open(src, "wb") as f:
                f.write(b"x" * 5000)
            try:
                r.put(src, dst)
            except RuntimeError as e:
                self.assertEqual(os.listdir(os.path.dirname(dst)), [])
                return calls, None, str(e)
            with open(dst, "rb") as f:
                return calls, f.read(), None

    def test_short_copy_retries_then_lands(self):
        calls, got, err = self.put_with(drop_first=1)
        self.assertIsNone(err)
        self.assertEqual(len(calls), 2)
        self.assertEqual(got, b"x" * 5000)

    def test_always_short_raises_and_leaves_no_file(self):
        calls, got, err = self.put_with(drop_first=3)
        self.assertEqual(len(calls), 3)
        self.assertIn("short copy: 0 of 5000 bytes", err)
