#!/usr/bin/env python3
"""The judge of pane_drag.py (RFD 0022 item 1) on synthetic traces: input to move, blank frames, layout jumps,
frames over 8.33 ms and the pixel-late count, and the xbench report section that publishes them.
Run: python3 -I scripts/ci/frame-pacing/tests/test_pane_drag.py"""
import itertools
import json, os, sys, tempfile, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "..", "perf-bench"))
import pane_drag as pd  # noqa: E402

R = 1000 / 120


def row(pane, x, y, w, h, alpha=1.0):
    return [pane, x, y, w, h, alpha, 0]


def trace(frames, t0=100.0):
    """`frames`: per display frame, (panes rows, late rows, tabs rows)."""
    return {"t0_s": t0, "refresh_ms": R,
            "samples": [{"t": i * R, "panes": p, "late": l, "tabs": tb, "window": [1600, 1000]}
                        for i, (p, l, tb) in enumerate(frames)]}


BEFORE = [row("a", 0, 0, 800, 1000), row("b", 800, 0, 800, 1000)]
AFTER = [row("a", 0, 0, 800, 1000), row("b", 800, 0, 800, 500), row("c", 800, 500, 800, 500)]


def drop(frames, press_frame=5, up_frame=20, gesture="tab", **extra):
    t0 = 100.0
    return {"gesture": gesture, "kind": "chromium", "what": "split", "trace": trace(frames, t0),
            "press_s": t0 + press_frame * R / 1000 - 0.001, "first_move_s": t0 + (press_frame + 1) * R / 1000 - 0.001,
            "up_s": t0 + up_frame * R / 1000 - 0.001, **extra}


class Judge(unittest.TestCase):
    def test_a_clean_split_lands_in_one_frame_with_no_blank_and_no_jump(self):
        tabs_rest, tabs_lift = [["t1", 0, 100, 1]], [["t1", 0, 100, 0]]
        frames = [(BEFORE, [], tabs_rest)] * 7 + [(BEFORE, [], tabs_lift)] * 14 + [(AFTER, [], tabs_rest)] * 30
        got = pd.judge_drop(drop(frames))
        self.assertTrue(got["landed"])
        self.assertAlmostEqual(got["drop_ms"], 2 * R + 1, delta=0.5)  # sampled the frame after the up, shown at the next vsync
        self.assertEqual(got["blank_frames"], 0)
        self.assertEqual(got["jumps"], 0)
        self.assertEqual(got["panes_after"], 3)
        self.assertAlmostEqual(got["lift_ms"], 1 * R + 1, delta=0.5)

    def test_late_ground_and_a_pop_in_count_as_blank_frames(self):
        late_b = [row("b", 800, 0, 800, 500)]
        only_ab = AFTER[:2]
        frames = [(BEFORE, [], [])] * 21 + [(only_ab, late_b, [])] * 2 + [(AFTER, late_b, [])] + [(AFTER, [], [])] * 20
        got = pd.judge_drop(drop(frames))
        self.assertTrue(got["landed"])
        self.assertEqual(got["blank_frames"], 3)  # two with c missing (and b late), one with b late
        self.assertEqual(got["popin_pane_frames"], 2)

    def test_a_resize_without_a_new_pane_is_not_a_split(self):
        resized = [row("a", 0, 0, 900, 1000), row("b", 900, 0, 700, 1000)]
        frames = [(BEFORE, [], [])] * 21 + [(resized, [], [])] * 20
        got = pd.judge_drop(drop(frames))
        self.assertFalse(got["landed"])
        self.assertFalse(got["topology_matches"])
        self.assertIsNotNone(got["drop_ms"])
        self.assertIsNone(pd.summarize([got])["drop_ms"])

    def test_a_split_must_retain_the_original_panes(self):
        replaced = [row("d", 0, 0, 800, 1000), *AFTER[1:]]
        frames = [(BEFORE, [], [])] * 21 + [(replaced, [], [])] * 20
        got = pd.judge_drop(drop(frames))
        self.assertFalse(got["landed"])
        self.assertFalse(got["topology_matches"])

    def test_join_removes_one_pane_and_retains_the_others(self):
        frames = [(AFTER, [], [])] * 21 + [(BEFORE, [], [])] * 20
        got = pd.judge_drop(drop(frames, what="join"))
        self.assertTrue(got["landed"])
        self.assertTrue(got["topology_matches"])

    def test_a_resize_without_a_removed_pane_is_not_a_join(self):
        resized = [row("a", 0, 0, 900, 1000), row("b", 900, 0, 700, 1000)]
        frames = [(BEFORE, [], [])] * 21 + [(resized, [], [])] * 20
        got = pd.judge_drop(drop(frames, what="join"))
        self.assertFalse(got["landed"])
        self.assertFalse(got["topology_matches"])

    def test_failed_drop_blank_frames_do_not_inflate_successful_drop_average(self):
        resized = [row("a", 0, 0, 900, 1000), row("b", 900, 0, 700, 1000)]
        good = pd.judge_drop(drop([(BEFORE, [], [])] * 21 + [(AFTER, [], [])] * 20))
        bad = pd.judge_drop(drop([(BEFORE, [], [])] * 21 + [(resized, resized[:1], [])] * 3
                                 + [(resized, [], [])] * 20))
        self.assertTrue(good["landed"])
        self.assertFalse(bad["landed"])
        self.assertEqual(bad["blank_frames"], 3)
        summary = pd.summarize([good, bad])
        self.assertEqual(summary["blank_frames"], 3)
        self.assertEqual(summary["blank_frames_per_drop"], 0)

    def test_snapshot_tab_ownership_is_workspace_scoped(self):
        def workspace(key, pane, tabs):
            return {"id": "public-" + key, "key": key, "screens": [
                {"panes": [{"id": pane, "tabs": [{"id": tab} for tab in tabs]}]}]}
        snapshot = {"topology": {"loaded": True, "daemon_state": "connected", "settling": False,
                                 "workspaces": [workspace("w", "a", ["t1", "t2"]),
                                                workspace("other", "b", ["t3"])]}}
        self.assertEqual(pd.workspace_tab_ownership(snapshot, "w"), {"a": {"t1", "t2"}})
        self.assertEqual(pd.workspace_tab_ownership(snapshot, "public-w"), {"a": {"t1", "t2"}})
        self.assertIsNone(pd.workspace_tab_ownership(snapshot, "missing"))
        snapshot["topology"]["workspaces"][0]["screens"][0]["panes"][0]["tabs"].append({"id": "t1"})
        self.assertIsNone(pd.workspace_tab_ownership(snapshot, "w"))

    def test_snapshot_tab_ownership_refuses_unready_or_incomplete_evidence(self):
        topology = {"loaded": True, "daemon_state": "connected", "settling": False,
                    "workspaces": [{"id": "w", "screens": [{"panes": [{"id": "a"}]}]}]}
        self.assertIsNone(pd.workspace_tab_ownership({"topology": topology}, "w"))
        topology["workspaces"][0]["screens"][0]["panes"][0]["tabs"] = [{"id": "t"}]
        for state in ({"loaded": False}, {"daemon_state": "connecting"}, {"settling": True}):
            self.assertIsNone(pd.workspace_tab_ownership({"topology": {**topology, **state}}, "w"))

    def test_independent_outcome_overrides_motion_only_success(self):
        landed = {"landed": True}
        self.assertEqual(pd.apply_outcome(landed, "ownership", "mismatch")["landed"], False)
        self.assertEqual(landed["note"], "ownership mismatch")
        matched = {"landed": True}
        self.assertIs(pd.apply_outcome(matched, "ownership", "matched"), matched)
        self.assertTrue(matched["landed"])

    def test_split_ownership_requires_one_tab_from_the_requested_source(self):
        before = {"a": {"a1", "a2"}, "b": {"b1", "b2"}}
        good = {"a": {"a1"}, "b": {"b1", "b2"}, "c": {"a2"}}
        wrong = {"a": {"a1", "a2"}, "b": {"b1"}, "c": {"b2"}}
        unrelated = {"a": {"a1"}, "b": {"b1", "b3"}, "c": {"a2"}}
        self.assertEqual(pd.tab_drop_ownership("split", before, good, "a", "b", "a2"), "matched")
        self.assertEqual(pd.tab_drop_ownership("split", before, wrong, "a", "b", "a2"), "mismatch")
        self.assertEqual(pd.tab_drop_ownership("split", before, unrelated, "a", "b", "a2"), "mismatch")

    def test_tab_ownership_rejects_a_different_tab_that_happens_to_move(self):
        before = {"a": {"a1", "a2"}, "b": {"b1"}}
        wrong_tab = {"a": {"a1"}, "b": {"b1"}, "c": {"a2"}}
        self.assertEqual(pd.tab_drop_ownership("split", before, wrong_tab, "a", "b", "a1"), "mismatch")
        self.assertEqual(pd.tab_drop_ownership("split", before, wrong_tab, "a", "b", None), "unverified")

    def test_split_destination_requires_the_new_pane_to_touch_the_requested_target(self):
        before = {"a": (0, 0, 800, 1000), "b": (800, 0, 800, 1000)}
        adjacent = {"a": before["a"], "b": (800, 0, 800, 500), "c": (800, 500, 800, 500)}
        wrong_target = {"a": before["a"], "b": (800, 0, 800, 500), "c": (0, 500, 800, 500)}
        wrong_source = {"a": (0, 0, 800, 500), "b": before["b"], "c": (0, 500, 800, 500)}
        self.assertEqual(pd.split_destination_outcome(before, adjacent, "b"), "matched")
        self.assertEqual(pd.split_destination_outcome(before, wrong_target, "b"), "mismatch")
        self.assertEqual(pd.split_destination_outcome(before, wrong_source, "b"), "unverified")

    def test_join_ownership_requires_the_requested_destination(self):
        before = {"a": {"a1"}, "b": {"b1"}, "c": {"c1"}}
        good = {"b": {"b1", "a1"}, "c": {"c1"}}
        wrong = {"b": {"b1"}, "c": {"c1", "a1"}}
        lost = {"b": {"b1"}, "c": {"c1"}}
        self.assertEqual(pd.tab_drop_ownership("join", before, good, "a", "b", "a1"), "matched")
        self.assertEqual(pd.tab_drop_ownership("join", before, wrong, "a", "b", "a1"), "mismatch")
        self.assertEqual(pd.tab_drop_ownership("join", before, lost, "a", "b", "a1"), "mismatch")

    def test_ownership_requires_evidence_and_valid_fixture_preconditions(self):
        before = {"a": {"a1", "a2"}, "b": {"b1"}}
        self.assertEqual(pd.tab_drop_ownership("split", before, None, "a", "b", "a1"), "unverified")
        self.assertEqual(pd.tab_drop_ownership("split", before, before, "a", "missing", "a1"), "unverified")
        self.assertEqual(pd.tab_drop_ownership("join", before, before, "a", "b", "a1"), "unverified")
        self.assertEqual(pd.tab_drop_ownership("split", before, before, "a", "a", "a1"), "unverified")
        self.assertEqual(pd.tab_drop_ownership("split", before, before, "a", "b", "missing"), "unverified")
        self.assertEqual(pd.split_destination_outcome(before, before, "b"), "mismatch")

    def test_return_join_uses_the_verified_split_pane_not_an_unrelated_new_pane(self):
        class FakeDriver:
            def __init__(self, created):
                self.created = created
                self.tab_id = "a2"
                self.calls = []
                self.before = {"a": (0, 0, 800, 1000), "b": (800, 0, 800, 1000)}
                self.after = {**self.before, "unrelated": (0, 500, 400, 500), "c": (800, 500, 800, 500)}

            def left(self):
                return 100

            def panes(self):
                return self.after if self.calls else self.before

            def strips(self):
                return None

            def strip_of(self, rect, strips):
                ids = ["a1", self.tab_id] if rect == self.before["a"] else [self.tab_id]
                return {"tabs": [{"id": tab_id, "frame": [rect[0], rect[1], 100, 30]} for tab_id in ids]}

            def measure(self, start, end, modifiers, meta, name):
                self.calls.append(meta)
                return {"ownership": "matched", "created_pane": self.created, "landed": True}

        driver = FakeDriver("c")
        pd.Driver.tab_drops(driver, 2, {"a": "chromium"})
        self.assertEqual(len(driver.calls), 2)
        self.assertEqual(driver.calls[0]["tab_id"], "a2")
        self.assertEqual(driver.calls[1]["tab_id"], "a2")
        self.assertEqual(driver.calls[1]["source_pane"], "c")
        self.assertEqual(driver.calls[1]["target_pane"], "a")
        missing = FakeDriver("missing")
        pd.Driver.tab_drops(missing, 2, {"a": "chromium"})
        self.assertEqual(len(missing.calls), 1)

    def test_swap_exchanges_the_two_pane_rectangles_and_keeps_tab_ownership(self):
        before = {"a": (0, 0, 800, 1000), "b": (800, 0, 800, 500), "c": (800, 500, 800, 500)}
        owners = {"a": {"a1", "a2"}, "b": {"b1"}, "c": {"c1"}}
        after = {**before, "a": before["b"], "b": before["a"]}
        self.assertEqual(pd.pane_swap_outcome(before, after, owners, owners, "a", "b"), "matched")
        self.assertEqual(pd.pane_swap_outcome(after, before, owners, owners, "a", "b"), "matched")
        self.assertEqual(pd.pane_swap_outcome(before, after, owners, owners, "b", "a"), "matched")

    def test_swap_rejects_unrelated_geometry_or_tab_changes(self):
        before = {"a": (0, 0, 400, 500), "b": (400, 0, 400, 500), "c": (800, 0, 400, 500)}
        owners = {"a": {"a1"}, "b": {"b1"}, "c": {"c1"}}
        wrong_pair = {**before, "a": before["c"], "c": before["a"]}
        correct = {**before, "a": before["b"], "b": before["a"]}
        changed_tabs = {**owners, "a": {"b1"}, "b": {"a1"}}
        self.assertEqual(pd.pane_swap_outcome(before, before, owners, owners, "a", "b"), "mismatch")
        self.assertEqual(pd.pane_swap_outcome(before, wrong_pair, owners, owners, "a", "b"), "mismatch")
        self.assertEqual(pd.pane_swap_outcome(before, correct, owners, changed_tabs, "a", "b"), "mismatch")
        self.assertEqual(pd.pane_swap_outcome(before, {**correct, "c": (900, 0, 400, 500)}, owners, owners, "a", "b"), "mismatch")

    def test_swap_refuses_incomplete_or_degenerate_evidence(self):
        before = {"a": (0, 0, 400, 500), "b": (400, 0, 400, 500)}
        owners = {"a": {"a1"}, "b": {"b1"}}
        self.assertEqual(pd.pane_swap_outcome(before, None, owners, owners, "a", "b"), "unverified")
        self.assertEqual(pd.pane_swap_outcome(before, before, owners, None, "a", "b"), "unverified")
        self.assertEqual(pd.pane_swap_outcome(before, before, owners, owners, "a", "a"), "unverified")
        same_slot = {**before, "b": before["a"]}
        self.assertEqual(pd.pane_swap_outcome(same_slot, before, owners, owners, "a", "b"), "unverified")
        bad = {**before, "b": (float("nan"), 0, 400, 500)}
        self.assertEqual(pd.pane_swap_outcome(before, bad, owners, owners, "a", "b"), "unverified")

    def test_swap_geometry_tolerance(self):
        before = {"a": (0, 0, 400, 500), "b": (400, 0, 400, 500)}
        owners = {"a": {"a1"}, "b": {"b1"}}
        after = {"a": (400.5, 0, 400, 500), "b": (0, 0, 400, 500)}
        self.assertEqual(pd.pane_swap_outcome(before, after, owners, owners, "a", "b"), "matched")
        after["a"] = (400.51, 0, 400, 500)
        self.assertEqual(pd.pane_swap_outcome(before, after, owners, owners, "a", "b"), "mismatch")

    def test_swap_all_small_layout_permutations(self):
        # Independent slot-order oracle: only the transposition of the requested pair is valid.
        cases = matched = 0
        for n in range(2, 7):
            ids = tuple(range(n))
            rects = [(i * 400, 0, 400, 500) for i in ids]
            before = dict(zip(ids, rects))
            owners = {i: {f"tab-{i}"} for i in ids}
            for a, b in itertools.combinations(ids, 2):
                expected = list(ids)
                expected[a], expected[b] = expected[b], expected[a]
                for order in itertools.permutations(ids):
                    after = dict(zip(order, rects))
                    got = pd.pane_swap_outcome(before, after, owners, owners, a, b)
                    valid = list(order) == expected
                    self.assertEqual(got == "matched", valid)
                    cases += 1
                    matched += int(valid)
        self.assertEqual(cases, 12164)
        self.assertEqual(matched, 35)

    def test_a_pane_that_moves_after_it_rested_is_a_jump(self):
        moved = [row("a", 0, 0, 800, 1000), row("b", 800, 0, 800, 520), row("c", 800, 520, 800, 480)]
        frames = [(BEFORE, [], [])] * 21 + [(AFTER, [], [])] * 8 + [(moved, [], [])] * 10
        got = pd.judge_drop(drop(frames))
        self.assertEqual(got["jumps"], 2)  # b and c both moved after resting
        self.assertEqual({j[0] for j in got["jumped"]}, {"b", "c"})

    def test_a_held_tick_whose_vsync_is_before_the_up_still_counts_as_the_commit(self):
        # The drop's work held the tick: its vsync time is 0.7 ms before the up, but it shows the new layout.
        frames = [(BEFORE, [], [])] * 20 + [(AFTER, [], [])] * 30
        got = pd.judge_drop(drop(frames, up_frame=20.2))
        self.assertTrue(got["landed"])
        self.assertEqual(got["blank_frames"], 0)

    def test_a_pane_that_pops_in_late_is_blank_not_a_jump(self):
        frames = [(BEFORE, [], [])] * 21 + [(AFTER[:2], [], [])] * 6 + [(AFTER, [], [])] * 20
        got = pd.judge_drop(drop(frames))
        self.assertEqual(got["popin_pane_frames"], 6)
        self.assertEqual(got["jumps"], 0)

    def test_a_drop_with_no_trace_still_counts_as_not_landed(self):
        got = pd.judge_drop({"gesture": "pane", "press_s": 1, "up_s": 2, "trace": {}})
        self.assertEqual(got["gesture"], "pane")
        self.assertEqual(pd.summarize([got])["drops"], 1)

    def test_a_pane_swap_lands_on_the_strips_change(self):
        rest, swapped = [["t1", 0, 100, 1], ["t2", 800, 100, 1]], [["t2", 0, 100, 1], ["t1", 800, 100, 1]]
        frames = [(BEFORE, [], rest)] * 21 + [(BEFORE, [], swapped)] * 20
        got = pd.judge_drop(drop(frames, gesture="pane"))
        self.assertTrue(got["landed"])
        self.assertEqual(got["jumps"], 0)

    def test_stall_stacks_keep_the_apps_frames_longest_first(self):
        hangs = {"records": [{"duration_ms": 40, "kind": "stall", "frames": ["libsystem x", "CmuxNextApp a"]},
                             {"duration_ms": 120.04, "kind": "stall", "frames": ["AppKit y", "CmuxNextBridge b"]}]}
        got = pd.stall_stacks(hangs)
        self.assertEqual([g["ms"] for g in got], [120.0, 40])
        self.assertEqual(got[0]["frames"], ["CmuxNextBridge b"])

    def test_no_layout_change_is_not_landed(self):
        got = pd.judge_drop(drop([(BEFORE, [], [])] * 40))
        self.assertFalse(got["landed"])

    def test_frames_over_budget_split_into_drag_and_drop(self):
        t0 = 100.0
        frames = {"intervals_ms": [R] * 10 + [3 * R] + [R] * 10, "main_ms": [2.0] * 5 + [9.5] + [2.0] * 9 + [12.0] + [2.0] * 5,
                  "first_frame_s": t0, "refresh_ms": R}
        got = pd.frame_phases(frames, press_s=t0, up_s=t0 + 14 * R / 1000)  # the long interval ends at 13 R
        self.assertEqual(got["drag_main_over_8_33"], 1)
        self.assertEqual(got["drop_main_over_8_33"], 1)
        self.assertEqual(got["drag_missed"], 1)
        self.assertEqual(got["drop_missed"], 0)
        self.assertEqual(got["drop_main_max_ms"], 12.0)

    def test_pixel_late_counts_frames_after_rest_that_differ_from_the_final_picture(self):
        width = 200
        head = {"width": width, "height": 100, "rows": [20, 60], "columns": []}
        painted = bytes([10, 20, 30, 255]) * width * 2
        blank = bytes([0, 0, 0, 255]) * width * 2
        frames = [(1.0, painted), (1.1, painted), (2.0, blank), (2.1, blank), (2.2, painted), (2.3, painted)]
        got = pd.pixel_late(head, frames, 1.0, {"a": (0, 0, 200, 100, 1)}, after_s=1.5, rest_rects={"a": (0, 0, 200, 100, 1)},
                            before_s=1.5)
        self.assertEqual(got["pixel_late_frames"], 2)
        self.assertEqual(got["pixel_noise_frames"], 0)

    def test_summary_and_report_section(self):
        frames = [(BEFORE, [], [])] * 21 + [(AFTER, [], [])] * 30
        each = [pd.judge_drop(drop(frames)) for _ in range(2)]
        summary = pd.summarize(each)
        self.assertEqual(summary["landed"], 2)
        self.assertEqual(summary["blank_frames_per_drop"], 0)
        # procs.py loads /usr/lib/libproc.dylib at import (macOS only): an empty module stands in on Linux, for this
        # import only (as scripts/perf-bench/tests/test_keep_movies.py does).
        import types
        stub = None
        try:
            import procs  # noqa: F401
        except OSError:
            stub = sys.modules["procs"] = types.ModuleType("procs")
        try:
            import xbench  # noqa: E402
        finally:
            if stub is not None and sys.modules.get("procs") is stub:
                del sys.modules["procs"]
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "pane-drag.json")
            json.dump({"counts": [{"asked": 2, "setup": {"panes": 2}, "tab": summary, "pane": {"drops": 0, "each": [{"error": "x"}]}}],
                       "theirs": pd.theirs()}, open(path, "w"))
            rows, lines = xbench.pane_drag_rows(path)
        text = "\n".join(lines)
        self.assertIn("| Tab drag | 2 | 2/2 |", text)
        self.assertIn("Pane header drag | 2 | not run: x", text)
        self.assertIn("Claude Code desktop", text)
        self.assertIn("pane-drag-tab-2-input-to-move", rows)


if __name__ == "__main__":
    unittest.main()
