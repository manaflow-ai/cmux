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




class NightlyTimingSPRTTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path = ROOT / "scripts" / "ci" / "nightly_timing.py"
        spec = importlib.util.spec_from_file_location("nightly_timing", path)
        cls.timing = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.timing)

    def test_kl_balanced_pair_aligns_llr_neutral_slope_to_threshold(self):
        for pc, side in ((0.10, 0.07), (0.1792, 0.1942), (0.50, 0.45), (0.85, 0.88)):
            p0, p1 = self.timing.kl_balanced_pair(pc, side)
            kl0 = self.timing._kl_bernoulli(pc, p0)
            kl1 = self.timing._kl_bernoulli(pc, p1)
            self.assertAlmostEqual(kl0, kl1, places=6)
            sprt = self.timing.BernoulliSPRT(p0, p1, alpha=0.005, beta=0.005)
            self.assertAlmostEqual(sprt.expected_drift(pc), 0.0, places=5)

    def test_bernoulli_sprt_monte_carlo_type_i_and_type_ii_calibration(self):
        import random
        import statistics

        rng = random.Random(20261215)
        alpha, beta = 0.01, 0.01
        p0, p1 = self.timing.kl_balanced_pair(0.10, 0.07)
        trials_cap = 4000
        reps = 1500

        false_alarms, n_h0 = 0, []
        for _ in range(reps):
            test = self.timing.BernoulliSPRT(p0, p1, alpha, beta, min_samples=32)
            for _step in range(trials_cap):
                test.observe(rng.random() < p0)
                if test.check() is not None:
                    break
            verdict = test.decision or ("fail" if test.k / test.n > 0.10 else "pass")
            if verdict == "fail":
                false_alarms += 1
            n_h0.append(test.n)

        missed, n_h1 = 0, []
        for _ in range(reps):
            test = self.timing.BernoulliSPRT(p0, p1, alpha, beta, min_samples=32)
            for _step in range(trials_cap):
                test.observe(rng.random() < p1)
                if test.check() is not None:
                    break
            verdict = test.decision or ("fail" if test.k / test.n > 0.10 else "pass")
            if verdict == "pass":
                missed += 1
            n_h1.append(test.n)

        self.assertLessEqual(false_alarms / reps, 0.015, f"empirical Type-I {false_alarms/reps:.4f} exceeded bound")
        self.assertLessEqual(missed / reps, 0.015, f"empirical Type-II {missed/reps:.4f} exceeded bound")
        self.assertLess(statistics.mean(n_h0), 350, "SPRT did not achieve expected H0 sample reduction")
        self.assertLess(statistics.mean(n_h1), 300, "SPRT did not achieve expected H1 sample reduction")

    def test_simulate_sprt_early_stops_on_pass_wall_regression_and_ok_regression(self):
        g = {"publish": {"name": "publish", "needs": [], "on_failure": False, "class": "linux", "steps": []}}
        scenarios_ok = ([{"jobs": {"publish": [0, 100, True, [], {}]}} for _ in range(80)]
                        + [{"jobs": {"publish": [0, 100, False, [], {}]}} for _ in range(20)])
        hist = {"build_runs": 100, "needs": {"publish": []},
                "jobs": {"publish": {"ran": 100, "fail": 20, "run": [100], "start_lag": [0], "steps": {}}},
                "scenarios": scenarios_ok}
        baseline = {"wall_p50_s": 100.0, "wall_p90_s": 100.0, "reach_ok": 0.80}

        res_pass = self.timing.simulate(g, hist, 4000, ["publish"], seed=11, base=g, sprt_baseline=baseline)
        self.assertTrue(res_pass["sprt"]["stopped_early"])
        self.assertLess(res_pass["trials"], 1200)
        self.assertEqual(res_pass["sprt"]["decisions"], {"wall_p90": "pass", "reach_ok": "pass"})
        self.assertEqual(self.timing.regressions(baseline, res_pass), [])

        hist_slow = {**hist, "scenarios": ([{"jobs": {"publish": [0, 400, True, [], {}]}} for _ in range(80)]
                                           + [{"jobs": {"publish": [0, 400, False, [], {}]}} for _ in range(20)])}
        res_slow = self.timing.simulate(g, hist_slow, 4000, ["publish"], seed=11, base=g, sprt_baseline=baseline)
        self.assertTrue(res_slow["sprt"]["stopped_early"])
        self.assertLess(res_slow["trials"], 1200)
        self.assertEqual(res_slow["sprt"]["decisions"]["wall_p90"], "fail")
        self.assertTrue(self.timing.regressions(baseline, res_slow))

        hist_fail = {**hist, "scenarios": ([{"jobs": {"publish": [0, 100, True, [], {}]}} for _ in range(50)]
                                           + [{"jobs": {"publish": [0, 100, False, [], {}]}} for _ in range(50)])}
        res_fail = self.timing.simulate(g, hist_fail, 4000, ["publish"], seed=11, base=g, sprt_baseline=baseline)
        self.assertTrue(res_fail["sprt"]["stopped_early"])
        self.assertLess(res_fail["trials"], 1200)
        self.assertEqual(res_fail["sprt"]["decisions"]["reach_ok"], "fail")
        self.assertTrue(self.timing.regressions(baseline, res_fail))

        hist_zero = {**hist, "scenarios": [{"jobs": {"publish": [0, 100, False, [], {}]}} for _ in range(100)]}
        res_zero = self.timing.simulate(g, hist_zero, 4000, ["publish"], seed=11, base=g, sprt_baseline=baseline)
        self.assertTrue(res_zero["sprt"]["stopped_early"])
        self.assertLessEqual(res_zero["trials"], 300)
        self.assertEqual(res_zero["reach_ok"], 0.0)
        self.assertTrue(self.timing.regressions(baseline, res_zero))

    def test_cli_check_compare_no_sprt_and_write_baseline(self):
        with TemporaryDirectory() as folder:
            work = Path(folder)
            wf = work / "nightly.yml"
            wf.write_text("jobs:\n  publish:\n    runs-on: ubuntu-latest\n")
            hist = work / "history.json"
            scenarios = ([{"jobs": {"publish": [0, 100, True, [], {}]}} for _ in range(80)]
                         + [{"jobs": {"publish": [0, 100, False, [], {}]}} for _ in range(20)])
            hist.write_text(json.dumps({
                "build_runs": 100, "needs": {"publish": []},
                "jobs": {"publish": {"ran": 100, "fail": 20, "run": [100], "start_lag": [0], "steps": {}}},
                "scenarios": scenarios,
            }))
            base_path = work / "baseline.json"
            self.assertEqual(self.timing.main([
                "check", "--workflow", str(wf), "--history", str(hist), "--baseline", str(base_path),
                "--target", "publish", "--trials", "500", "--write-baseline",
            ]), 0)
            self.assertTrue(base_path.exists())
            self.assertEqual(self.timing.main([
                "check", "--workflow", str(wf), "--history", str(hist), "--baseline", str(base_path),
                "--target", "publish", "--trials", "4000",
            ]), 0)
            self.assertEqual(self.timing.main([
                "check", "--workflow", str(wf), "--history", str(hist), "--baseline", str(base_path),
                "--target", "publish", "--trials", "4000", "--no-sprt",
            ]), 0)
            self.assertEqual(self.timing.main([
                "compare", "--base", str(wf), "--head", str(wf), "--history", str(hist),
                "--target", "publish", "--trials", "4000",
            ]), 0)
            self.assertEqual(self.timing.main([
                "compare", "--base", str(wf), "--head", str(wf), "--history", str(hist),
                "--target", "publish", "--trials", "4000", "--no-sprt",
            ]), 0)


if __name__ == "__main__":
    r = run_guard()
    sys.stdout.write(r.stdout)
    sys.stderr.write(r.stderr[-2000:])
    if r.returncode:
        sys.exit(r.returncode)
    result = unittest.main(exit=False)
    sys.exit(not result.result.wasSuccessful())
