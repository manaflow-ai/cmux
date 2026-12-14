#!/usr/bin/env python3
"""nightly.yml's timing against the accepted numbers (scripts/ci/nightly_timing.py check).

Leo, 2026-12-11 ~02:10Z: "perhaps we ought to also have runner simulators that go faster-than-real time." The job
graph of the checkout's nightly.yml is played 4,000 times with recorded dependency waits, job durations and outcomes
(scripts/ci/nightly_timing_history.json). A change that adds a need on the
publish path, a slow step to it, or a job that fails often fails here when the p90 wall to the publish grows past
10% (120 s at least) or the share of runs that reach it green falls 3 points. About 1 s. Output is relative only.
"""
import importlib.util
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]


def run_guard():
    cmd = [sys.executable, str(ROOT / "scripts" / "ci" / "nightly_timing.py"), "check"]
    if workflow := os.getenv("NIGHTLY_TIMING_TEST_WORKFLOW"):
        cmd += ["--workflow", workflow]
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)


class NightlyTimingCalibrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path = ROOT / "scripts" / "ci" / "nightly_timing.py"
        spec = importlib.util.spec_from_file_location("nightly_timing", path)
        cls.timing = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.timing)

    def test_controller_history_replays_last_need_and_measured_phases(self):
        with TemporaryDirectory() as folder:
            work = Path(folder)
            workflow = work / "nightly.yml"
            workflow.write_text("""jobs:
  early: {}
  late: {}
  extra-0: {}
  extra-1: {}
  nightly-next-one:
    needs: [early, late, extra-0]
    steps:
      - name: Build nightly app (Release)
""")
            logs = work / "build.log"
            logs.write_text("""nightly build phase: setup (cache) took 4 s (at 4 s)
nightly build phase: xcodebuild (status 0) took 6 s (at 10 s)
""")
            self.assertEqual(self.timing.phase_profiles(logs), [{"setup (cache)": 4, "xcodebuild": 6}])
            records = work / "jobs.jsonl"
            names = ["early", "late", "nightly-next-one", *(f"extra-{i}" for i in range(5))]
            ends = [20, 25, 80, 60, 20, 20, 20, 20]
            durations = [10, 10, 35, 10, 10, 10, 10, 10]
            with records.open("w") as f:
                for name, end, duration in zip(names, ends, durations):
                    row = {"run": 1, "job": name, "at": f"2026-12-10T00:{end // 60:02d}:{end % 60:02d}Z",
                           "seconds": duration, "queue": 1, "conclusion": "success",
                           "workflow_path": ".github/workflows/nightly.yml"}
                    if name == "nightly-next-one":
                        row.update(runner_name="phase-builder-1",
                                   steps=[{"n": "Build nightly app (Release)", "s": 20}])
                    if name == "extra-1":
                        row["conclusion"] = "failure"
                    print(json.dumps(row), file=f)
            out = work / "history.json"
            self.assertEqual(self.timing.main(["history", str(records), "--workflow", str(workflow),
                                               "--phase-log", str(logs), "--phase-runner-prefix", "phase-builder-",
                                               "--out", str(out)]), 0)
            hist = json.loads(out.read_text())
            job = "nightly-next-one"
            self.assertEqual(hist["jobs"][job]["start_lag"], [20])
            graph = self.timing.graph(workflow)
            result = self.timing.simulate(graph, hist, 1, [job])
            self.assertEqual(result["wall_p50_s"], 71)
            self.assertEqual(self.timing.real_numbers(hist, [job])["wall_p50_s"], 71)
            result = self.timing.simulate(graph, hist, 1, [job], phase_scale={"xcodebuild": 0})
            self.assertEqual(result["wall_p50_s"], 59)
            graph["extra-0"]["needs"] = ["extra-1"]
            result = self.timing.simulate(graph, hist, 1, [job])
            self.assertEqual(result["wall_p50_s"], 71)
            graph[job]["needs"] = ["early"]
            result = self.timing.simulate(graph, hist, 1, [job])
            self.assertEqual(result["wall_p50_s"], 66)

    def test_legacy_history_still_uses_queue(self):
        g = {"target": {"name": "target", "needs": [], "on_failure": False, "class": "linux", "steps": []}}
        hist = {"build_runs": 1, "jobs": {"target": {
            "ran": 1, "fail": 0, "queue": [20], "run": [5], "steps": {}
        }}}
        result = self.timing.simulate(g, hist, 1, ["target"])
        self.assertEqual(result["wall_p50_s"], 25)
        result = self.timing.simulate(g, hist, 1, ["target"], lag_scale={"target": 0.5})
        self.assertEqual(result["wall_p50_s"], 15)

    def test_lag_experiment_preserves_parallel_join_and_execution(self):
        def node(name, needs=()):
            return {"name": name, "needs": list(needs), "on_failure": False, "class": "linux", "steps": []}

        g = {"resolve": node("resolve"), "webviews": node("webviews"),
             "publish": node("publish", ("resolve", "webviews"))}
        hist = {"build_runs": 1, "needs": {key: j["needs"] for key, j in g.items()},
                "jobs": {key: {"ran": 1, "fail": 0, "run": [60], "steps": {}} for key in g},
                "scenarios": [{"jobs": {"resolve": [900, 60, True, [], {}],
                                        "webviews": [840, 60, True, [], {}],
                                        "publish": [20, 40, True, [], {}]}}]}
        baseline = self.timing.simulate(g, hist, 1, ["publish"])
        self.assertEqual(baseline["wall_p50_s"], 1020)
        only_resolve = self.timing.simulate(g, hist, 1, ["publish"], lag_scale={"resolve": 0})
        self.assertEqual(only_resolve["wall_p50_s"], 960)
        self.assertEqual(only_resolve["critical_path"], ["publish", "webviews"])
        both = self.timing.simulate(g, hist, 1, ["publish"], lag_scale={"resolve": 0, "webviews": 0})
        self.assertEqual(both["wall_p50_s"], 120)
        self.assertEqual(both["reach_ok"], baseline["reach_ok"])
        self.assertEqual(both["lag_scale"], {"resolve": 0, "webviews": 0})
        self.assertEqual(self.timing.simulate(g, hist, 1, ["publish"]), baseline)
        with self.assertRaisesRegex(ValueError, "unknown workflow job"):
            self.timing.simulate(g, hist, 1, ["publish"], lag_scale={"typo": 0})
        with self.assertRaisesRegex(ValueError, "invalid lag scale"):
            self.timing.simulate(g, hist, 1, ["publish"], lag_scale={"resolve": -1})
        hist["scenarios"][0]["jobs"]["publish"][2] = False
        failed = self.timing.simulate(g, hist, 1, ["publish"], lag_scale={"resolve": 0, "webviews": 0})
        self.assertEqual(failed["reach_ok"], 0)
        self.assertIsNone(failed["wall_p50_s"])


if __name__ == "__main__":
    r = run_guard()
    sys.stdout.write(r.stdout)
    sys.stderr.write(r.stderr[-2000:])
    if r.returncode:
        sys.exit(r.returncode)
    result = unittest.main(exit=False)
    sys.exit(not result.result.wasSuccessful())
