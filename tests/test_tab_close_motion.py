#!/usr/bin/env python3
"""scripts/measure/tab-close-motion.py: its judge reads a frame trace of the tab strip and names every tick that
breaks a frame rule (a tab with no title while it still has room, a gap, a tab over another, the + away from the
last tab), and passes a close that Chrome would draw. No app: the traces here are made up."""
from __future__ import annotations

import importlib.util
import json
import os
import socket
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("tab_close_motion", ROOT / "scripts/measure/tab-close-motion.py")
motion = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(motion)

FRAME = 1000 / 120
TITLE_X = 30.0
PLUS_GAP = 4.0


def eased(t):
    t = min(1.0, max(0.0, t))
    return 1 - (1 - t) ** 2


def tab(name, x, width, title=True, icon=True):
    """A cell as the app reports it: its title cut where the tab's room ends."""
    end = TITLE_X + max(0.0, width - TITLE_X - 12)
    return [name, x, width, 1.0, 1.0 if icon else 0.0, 1.0 if title else 0.0, TITLE_X, end]


def close_trace(hides_title=False, gap=0.0, plus_lag=0.0, late_ms=0.0, missed_tick=None):
    """Three tabs 200 pt wide in a strip with room to spare; the last one closes at 100 ms over 200 ms."""
    samples, keys = [], [10.0 + 0.1]
    t = 0.0
    index = 0
    while t <= 1200:
        index += 1
        if missed_tick is not None and index == missed_tick:
            t += FRAME
            continue
        progress = eased((t - 100 - late_ms) / 200) if t >= 100 + late_ms else 0.0
        width = 200 * (1 - progress)
        cells = [tab("a", 0, 200), tab("b", 200, 200)]
        if width > 0:
            closing = tab("c", 400 + (gap if 0 < progress < 1 else 0), width, title=not (hides_title and progress > 0))
            cells.append(closing)
        end = 400 + width
        plus = end + PLUS_GAP + (plus_lag if 0 < progress < 1 else 0)
        samples.append({"t": round(t, 3), "tabs": cells, "plus": [plus]})
        t += FRAME
    return samples, {"name": "close", "keys": keys}


def open_trace(swap_ms=None, restart_ms=None):
    """Two tabs 200 pt wide; a third opens after them at 100 ms over 200 ms. `swap_ms`: its cell changes id that long
    into the open (the stand-in becomes the daemon's tab). `restart_ms`: its tween starts over from where it is."""
    samples, t = [], 0.0
    while t <= 1200:
        since = t - 100
        if since < 0:
            width = 0.0
        elif restart_ms is not None and since >= restart_ms:
            at_restart = 200 * eased(restart_ms / 200)
            width = at_restart + (200 - at_restart) * eased((since - restart_ms) / 200)
        else:
            width = 200 * eased(since / 200)
        cells = [tab("a", 0, 200), tab("b", 200, 200)]
        if width > 0:
            cells.append(tab("pending_new" if swap_ms is not None and since < swap_ms else "new", 400, width))
        samples.append({"t": round(t, 3), "tabs": cells, "plus": [400 + width + PLUS_GAP]})
        t += FRAME
    return samples, {"name": "open", "keys": [10.0 + 0.1]}


class JudgeTests(unittest.TestCase):
    def judge(self, **how):
        samples, act = close_trace(**how)
        out = motion.judge(act, samples, [], 10.0, FRAME, watched="c")
        out["fails"] = motion.bounds(out, FRAME, False)
        return out

    def test_a_close_that_keeps_its_title_passes(self):
        out = self.judge()
        self.assertEqual(out["problems"], [], out["problems"][:3])
        self.assertEqual(out["fails"], [])
        self.assertAlmostEqual(out["tween"]["ms"], 200, delta=FRAME)
        self.assertLess(out["first_frame_progress"], 0.1)

    def test_a_title_gone_while_the_tab_still_stands_is_named(self):
        # Aziz 2026-12-07: "the animation basically gets rid of the text and then animatedly shrinks the width".
        out = self.judge(hides_title=True)
        self.assertEqual(out["problem_kinds"], ["title"])
        self.assertTrue(out["fails"] and "title" in out["fails"][0], out["fails"])

    def test_a_gap_between_two_tabs_is_named(self):
        out = self.judge(gap=6.0)
        self.assertIn("edge", out["problem_kinds"])

    def test_a_tab_over_another_is_named(self):
        out = self.judge(gap=-30.0)
        self.assertIn("edge", out["problem_kinds"])

    def test_the_plus_away_from_the_last_tab_is_named(self):
        out = self.judge(plus_lag=25.0)
        self.assertEqual(out["problem_kinds"], ["plus"])

    def test_a_missed_tick_fails_the_bound(self):
        out = self.judge(missed_tick=20)
        self.assertTrue(any("tick was missed" in why for why in out["fails"]), out["fails"])

    def test_a_first_frame_far_into_the_tween_is_reported(self):
        # The strip's commit came 50 ms after its move began: the first frame that shows the close is past a third of it.
        samples, act = close_trace()
        late = [s for s in samples if not 100 <= s["t"] < 150]
        out = motion.judge(act, late, [], 10.0, FRAME, watched="c")
        self.assertGreater(out["first_frame_progress"], 0.35)
        self.assertTrue(any("first shown frame" in why for why in motion.bounds(out, FRAME, False)))

    def test_an_open_is_read_across_its_change_of_id(self):
        # Cmd-T opens a stand-in; the daemon's tab takes its cell 60 ms in. One tab, one tween.
        samples, act = open_trace(swap_ms=60)
        out = motion.judge(act, samples, [], 10.0, FRAME, watched=["new"])
        self.assertEqual(sorted(out["tab"]), ["new", "pending_new"])
        self.assertEqual((out["width_from"], out["width_to"]), (0.0, 200.0))
        self.assertLess(out["first_frame_progress"], 0.1)
        self.assertAlmostEqual(out["tween"]["ms"], 200, delta=FRAME)
        self.assertEqual(out["restarts"], 0)
        self.assertEqual(motion.bounds(out, FRAME, False), [])

    def test_an_open_that_starts_over_is_counted_and_fails(self):
        # A sync that moved no target restarted the open 90 ms in: it rests 290 ms after it began, as two ease-outs.
        samples, act = open_trace(restart_ms=90)
        out = motion.judge(act, samples, [], 10.0, FRAME, watched=["new"])
        self.assertEqual(out["restarts"], 1)
        self.assertTrue(any("moved for" in why for why in motion.bounds(out, FRAME, False)), motion.bounds(out, FRAME, False))
        # A tick that ran late (one step long, the next short) is no restart.
        samples, act = open_trace()
        late = [dict(s, tabs=[row if row[0] != "new" else tab("new", 400, min(200.0, row[2] + 6)) for row in s["tabs"]])
                if abs(s["t"] - 150) < FRAME / 2 else s for s in samples]
        self.assertEqual(motion.judge(act, late, [], 10.0, FRAME, watched=["new"])["restarts"], 0)

    def test_an_old_app_with_no_title_columns_is_judged_on_geometry_alone(self):
        samples, act = close_trace(hides_title=True)
        for sample in samples:
            sample["tabs"] = [row[:4] for row in sample["tabs"]]
        out = motion.judge(act, samples, [], 10.0, FRAME, watched="c")
        self.assertEqual(out["problems"], [])

    def test_reduce_motion_allows_one_changed_tick_per_press(self):
        samples, act = close_trace()
        out = motion.judge(act, samples, [], 10.0, FRAME, watched="c")
        self.assertTrue(any("Reduce Motion" in why for why in motion.bounds(out, FRAME, True)))

    def test_tabs_of_other_strips_do_not_count(self):
        samples, act = close_trace()
        for sample in samples:
            sample["tabs"].append(tab("elsewhere", 150, 200))
        self.assertIn("edge", motion.judge(act, samples, [], 10.0, FRAME, watched="c")["problem_kinds"])
        self.assertEqual(motion.judge(act, samples, [], 10.0, FRAME, foreign={"elsewhere"}, watched="c")["problems"], [])

    def test_a_finished_run_is_judged_again_from_its_folder(self):
        import json
        import tempfile
        samples, act = open_trace(swap_ms=60)
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(motion.again(folder, True), 3)  # no result.json: not judged, which is not a pass
            with open(f"{folder}/an-open.trace.json", "w") as handle:
                json.dump({"refresh_ms": FRAME, "t0_s": 10.0, "samples": samples}, handle)
            case = {"case": "an-open", "tabs": ["a", "b"], "trace": "/elsewhere/an-open.trace.json",
                    "events": [dict(act, tabs_before=["a", "b"], tabs_after=["a", "b", "new"])]}
            with open(f"{folder}/result.json", "w") as handle:
                json.dump({"cases": [case]}, handle)
            self.assertEqual(motion.again(folder, True), 0)
            with open(f"{folder}/result.json") as handle:
                judged = json.load(handle)
            self.assertEqual(judged["failures"], [])
            self.assertEqual(judged["cases"][0]["acts"][0]["restarts"], 0)
            # The same folder with a tween that started over fails the check.
            with open(f"{folder}/an-open.trace.json", "w") as handle:
                json.dump({"refresh_ms": FRAME, "t0_s": 10.0, "samples": open_trace(restart_ms=90)[0]}, handle)
            self.assertEqual(motion.again(folder, True), 1)
            self.assertEqual(motion.again(folder, False), 0)

    def test_every_case_names_known_presses(self):
        for name, plan in motion.CASES.items():
            self.assertTrue(plan["acts"], name)
            for presses in plan["acts"]:
                self.assertTrue(set(presses) <= set(motion.KEYS), name)


class AttachedAppTest(unittest.TestCase):
    """`--socket`: an app that already runs is asked over its control socket and is never launched or quit."""

    def serve(self, folder, replies):
        """A control socket in `folder` that answers one request per reply; the requests it got, the socket's path."""
        path, seen = os.path.join(folder, "s"), []
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(path)
        server.listen(4)

        def run():
            for reply in replies:
                conn, _ = server.accept()
                data = b""
                while not data.endswith(b"\n"):
                    data += conn.recv(65536)
                seen.append(json.loads(data))
                conn.sendall((json.dumps(reply) + "\n").encode())
                conn.close()
            server.close()

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        return path, seen, thread

    def test_a_request_is_one_json_line_and_its_result_comes_back(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as folder:
            path, seen, thread = self.serve(folder, [{"ok": True, "result": {"windows": [1]}}, {"ok": False, "error": "no such method"}])
            app = motion.Attached(path)
            app.launch(timeout=5)
            self.assertEqual(app.rpc("debug.nothing", {"a": 1}, timeout=5), {"error": "no such method"})
            thread.join(5)
            self.assertEqual([(r["method"], r["params"]) for r in seen], [("debug.windows", {}), ("debug.nothing", {"a": 1})])
            app.stop()  # the app is not the script's: nothing is sent
            self.assertEqual(len(seen), 2)

    def test_no_app_on_the_socket_is_a_launch_failure(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as folder:
            app = motion.Attached(os.path.join(folder, "none"))
            self.assertTrue(app.rpc("debug.windows", timeout=1).get("unreachable"))
            with self.assertRaises(RuntimeError):
                app.launch(timeout=1)


if __name__ == "__main__":
    unittest.main()
