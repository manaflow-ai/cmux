"""Verify the tab-close report preserves frame bounds and requires workload proof."""
from __future__ import annotations

import json
from pathlib import Path
import runpy
import sys
import tempfile
import unittest


BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))
from benchlib.bench import BenchError, Context
from benchlib.registry import load_all


HARNESS = runpy.run_path(str(BENCH_DIR.parent / "measure" / "tab-close-loading.py"))


class TabCloseLoadingTests(unittest.TestCase):
    def test_capture_requires_focus_dispatch_survivors_and_workload_proof(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        capture = Path(root.name)
        steps = []

        def step(title, result=None):
            entry = {"title": title, "status": "ok"}
            if result is not None:
                result_file = capture / f"rpc-{len(steps):02}.json"
                result_file.write_text(json.dumps(result))
                entry["resultFile"] = result_file.name
            steps.append(entry)

        def snapshot(target, tabs):
            return {"topology": {"focus": {"workspace": "ws", "tab": target},
                                 "workspaces": [{"id": "ws", "screens": [
                                     {"panes": [{"tabs": [{"id": tab} for tab in tabs]}]}]}]}}

        def sample(time, width):
            return {"t": time, "tabs": [["loading", 0, width, 1]] if width else []}

        step("Read topology before trial 1", snapshot("neighbor", ["neighbor"]))
        for when in ("after focus command", "after DOM wait", "at dispatch"):
            step(f"Trial 1 focus {when}", snapshot("loading", ["neighbor", "loading"]))
        step("Verify trial 1 is loading")
        step("Record Chromium loading events for trial 1", {"events": "loadingState(true, /trial-1)"})
        step("Send Cmd-W during trial 1", {"sent_host_s": 10, "key": {"action": "closeTab"}})
        step("Read the rendered frames for trial 1",
             {"t0_s": 10, "refresh_ms": 16, "samples": [sample(t, width) for t, width in
                 ((-32, 100), (-16, 100), (0, 100), (16, 90), (32, 0))]})
        step("Verify only the loading tab closed in trial 1", snapshot("neighbor", ["neighbor"]))
        step("Read renderer stall proof", {"value": {"/trial-1": {
            "stream_started_host_s": 8, "stream_ending_host_s": 17,
        }}})

        manifest = {"job": "a" * 24, "capture_step": "b" * 24, "host": "fleet-step:display",
                    "steps": steps}
        (capture / "result.json").write_text(json.dumps(manifest))
        report = HARNESS["read_capture"](capture)
        self.assertEqual(report["trials"], [{
            "trial": 1, "timings": {"motion_ms": [0, 32], "removal_ms": [16, 48], "refresh_ms": 16},
            "stream_confirmed_at_input": True, "renderer_stall_verified": False,
        }])

        report_path = capture / "report.json"
        report_path.write_text(json.dumps(report))
        bench = load_all()["tab-close-loading"]
        ctx = Context(bench=bench, build={"channel": "sha", "sha": "c" * 40}, host_role="anywhere")
        bench.ingest(ctx, report_path)
        self.assertEqual(ctx.host["name"], "display")
        self.assertEqual({row["metric"]: row["value"] for row in ctx.rows},
                         {"verified_trials": 1, "motion_ms_lower": 0, "motion_ms_upper": 32,
                          "removal_ms_lower": 16, "removal_ms_upper": 48})

        ctx.args["workload"] = "renderer-stall"
        with self.assertRaisesRegex(BenchError, "no verified renderer-stall"):
            bench.ingest(ctx, report_path)

        after = next(s["resultFile"] for s in steps if s["title"] == "Verify only the loading tab closed in trial 1")
        (capture / after).write_text(json.dumps(snapshot("neighbor", ["neighbor", "loading", "other"])))
        self.assertIsNone(HARNESS["read_capture"](capture)["trials"][0]["timings"])

    def test_stall_markers_bracket_dispatch(self):
        proof = {"stream_started_host_s": 8, "stream_ending_host_s": 17,
                 "busy": {"host_s": 9.5, "elapsed_ms": 100},
                 "finished": {"host_s": 11.2, "elapsed_ms": 1800}}
        self.assertTrue(HARNESS["renderer_stall"](proof, 10))
        self.assertFalse(HARNESS["renderer_stall"](proof, 11.15))
        proof.pop("finished")
        self.assertFalse(HARNESS["renderer_stall"](proof, 10))


if __name__ == "__main__":
    unittest.main()
