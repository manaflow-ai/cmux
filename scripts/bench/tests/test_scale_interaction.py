"""scale-interaction: a scale-interaction-bench.py report -> rows.

The fixture (fixtures/scale-interaction/report.json) is the harness's real report of a small run on a bench Mac
(2026-12-03: phases light and scale, 2 runs per action, 50 agent chats, 59 terminals, 33 Chromium pages), with each
flow's per-stall lists and per-row lists cut to their first entries and the host's own names replaced.
"""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib.bench import BenchError, Context  # noqa: E402
from benches.scale_interaction import BENCH, HARNESS  # noqa: E402

FIXTURE = Path(__file__).resolve().parent / "fixtures" / "scale-interaction" / "report.json"
ROOT = BENCH_DIR.parents[1]
FLOWS = ("idle", "tab", "terminal", "split_right", "split_down", "zoom", "pane_focus", "tab_switch", "browser_switch",
         "workspace", "new_workspace", "sidebar_scroll", "column_focus", "new_column")


def find(rows, metric, **labels):
    got = [r for r in rows if r["metric"] == metric and all(r["labels"].get(k) == v for k, v in labels.items())]
    assert len(got) == 1, (metric, labels, len(got))
    return got[0]


def context():
    return Context(bench=BENCH, build={"channel": "sha", "version": None, "sha": "d" * 40}, host_role="fleet",
                   timestamp="2026-12-03T00:00:00Z")


class ScaleInteractionTest(unittest.TestCase):
    def setUp(self):
        self.ctx = context()
        BENCH.ingest(self.ctx, FIXTURE)
        self.rows = self.ctx.rows

    def test_the_harness_is_in_the_tree(self):
        self.assertTrue((ROOT / HARNESS).is_file(), HARNESS)

    def test_every_flow_of_each_phase_has_its_main_thread_rows(self):
        for phase in ("light", "scale"):
            for flow in FLOWS:
                for metric in ("main_busy", "missed_frames", "stalls", "stall_total", "main_gap_max"):
                    find(self.rows, metric, phase=phase, flow=flow)

    def test_a_timed_action_is_a_row_per_op_and_column(self):
        close = find(self.rows, "visible", phase="scale", flow="tab", op="close")
        self.assertEqual((close["value"], close["p50"], close["p95"], close["n"], close["unit"]),
                         (44.05, 44.05, 64.36, 2, "ms"))
        self.assertEqual(find(self.rows, "visible", phase="scale", flow="tab", op="open")["value"], 46.8)
        self.assertEqual(find(self.rows, "key", phase="scale", flow="tab", op="close")["value"], 11.65)
        self.assertEqual(find(self.rows, "commit", phase="scale", flow="pane_focus", op="run")["p95"], 20.43)
        late = find(self.rows, "late_vsyncs", phase="scale", flow="pane_focus", op="run")
        self.assertEqual((late["value"], late["unit"]), (0.0, "count"))
        self.assertEqual(find(self.rows, "state", phase="scale", flow="new_column", op="new_column")["value"], 60.39)

    def test_the_main_threads_share_is_its_busy_time_over_the_flows_time(self):
        report = json.loads(FIXTURE.read_text(encoding="utf-8"))
        flow = report["phases"]["scale"]["tab"]
        want = round(100.0 * flow["frames"]["main_total_ms"] / (flow["seconds"] * 1000.0), 2)
        row = find(self.rows, "main_busy", phase="scale", flow="tab")
        self.assertEqual((row["value"], row["unit"], row["better"]), (want, "%", "lower"))
        self.assertEqual(find(self.rows, "missed_frames", phase="scale", flow="tab")["value"], 21.0)
        self.assertEqual(find(self.rows, "stalls", phase="scale", flow="tab")["value"], 4.0)
        self.assertEqual(find(self.rows, "stall_total", phase="scale", flow="tab")["value"], 148.0)
        self.assertEqual(find(self.rows, "main_gap_max", phase="scale", flow="tab")["value"], 40.0)

    def test_a_flow_without_timed_actions_still_reports(self):
        self.assertFalse([r for r in self.rows if r["labels"].get("flow") == "idle" and "op" in r["labels"]])
        find(self.rows, "main_busy", phase="light", flow="idle")

    def test_host_memory_is_a_condition_not_a_result(self):
        row = find(self.rows, "host_free_memory", phase="scale")
        self.assertEqual((row["value"], row["better"]), (74.0, "none"))

    def test_notes_and_host(self):
        self.assertEqual(self.ctx.host["name"], "bench-mac")
        self.assertTrue(any("59 terminal" in n and "33 chromium" in n for n in self.ctx.notes))
        self.assertTrue(any("New Column made no pane" in n for n in self.ctx.notes))

    def test_metric_identity_is_unique(self):
        keys = [(r["metric"], tuple(sorted(r["labels"].items()))) for r in self.rows]
        self.assertEqual(len(keys), len(set(keys)))

    def test_a_flow_the_build_cannot_time_is_a_note_and_no_row(self):
        # A build whose bench_create has no new_column: the harness reports the flow as not measured, never as zeros.
        report = json.loads(FIXTURE.read_text(encoding="utf-8"))
        reason = "not measured on this build: debug.new_tab bench_create has no new_column command (it has split_right)"
        report["phases"]["scale"]["new_column"] = {"not_measured": reason}
        # The sampler's phase is call graphs only: it gives no row either.
        report["phases"]["sampled"] = {"tab": report["phases"]["scale"]["tab"]}
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "report.json"
            path.write_text(json.dumps(report), encoding="utf-8")
            ctx = context()
            BENCH.ingest(ctx, path)
        self.assertFalse([r for r in ctx.rows if r["labels"].get("phase") == "scale" and r["labels"].get("flow") == "new_column"])
        self.assertFalse([r for r in ctx.rows if r["labels"].get("phase") == "sampled"])
        self.assertTrue(any("scale/new_column" in n and "not measured on this build" in n for n in ctx.notes))
        find(ctx.rows, "main_busy", phase="light", flow="new_column")

    def test_rejects_other_reports(self):
        with tempfile.TemporaryDirectory() as tmp:
            other = Path(tmp) / "report.json"
            other.write_text(json.dumps({"stress": {"angles": {}}}), encoding="utf-8")
            with self.assertRaises(BenchError):
                BENCH.ingest(context(), other)
            empty = Path(tmp) / "empty.json"
            empty.write_text(json.dumps({"phases": {}, "session": {"made": {}}}), encoding="utf-8")
            with self.assertRaises(BenchError):
                BENCH.ingest(context(), empty)


if __name__ == "__main__":
    unittest.main()
