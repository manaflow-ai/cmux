#!/usr/bin/env python3
"""scripts/ci/pr_landing_history.py: a merged PR's push-to-landed split, from fixtures (no network, no git)."""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("pr_landing_history", ROOT / "scripts/ci/pr_landing_history.py")
plh = importlib.util.module_from_spec(spec)
sys.modules["pr_landing_history"] = plh
spec.loader.exec_module(plh)

T0 = 1_796_000_000  # the push


def iso(t: float) -> str:
    import datetime as dt
    return dt.datetime.fromtimestamp(t, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def job(name, run, queued, start, done, conclusion="success", workflow="pr router"):
    return {"workflow": workflow, "job": name, "run": run, "at": iso(T0 + done), "seconds": done - start,
            "queue": start - queued, "conclusion": conclusion, "seg": "pr", "sha": "h" * 40,
            "steps": [{"n": "Run it", "s": done - start}]}


PR = {"number": 1, "headRefOid": "h" * 40, "additions": 3, "deletions": 1,
      "commits": {"nodes": [{"commit": {"parents": {"nodes": [{"oid": "a"}]},
                                       "checkSuites": {"nodes": [{"createdAt": iso(T0)}]}}}]}}
MERGE = {"pr": 1, "merged": T0 + 1500, "files": 1, "lines": 0, "areas": ["ci"]}


class Analyse(unittest.TestCase):
    def test_critical_chain_walks_needs_in_its_run(self):
        jobs = [job("route", 1, 10, 40, 100), job("compile", 1, 100, 160, 700), job("test", 1, 700, 760, 1000),
                job("lint", 1, 100, 110, 200)]
        row = plh.analyse(MERGE, PR, jobs)
        self.assertEqual(row["landable"], T0 + 1000)
        self.assertEqual([h["job"] for h in row["path"]], ["route", "compile", "test"])
        self.assertEqual(row["lines"], 4)
        seg = plh.segments(row)
        self.assertEqual(seg["landable to merged (merge tooling)"], 8.3)
        self.assertAlmostEqual(sum(seg.values()), 25.0, delta=0.3)  # the segments add up to push to merged

    def test_advisory_and_after_merge_jobs_gate_nothing(self):
        jobs = [job("route", 1, 0, 30, 100), job("warn", 2, 0, 10, 1400),
                job("x (advisory)", 3, 0, 10, 1400), job("risk evidence", 4, 0, 10, 1400, workflow="risk tier"),
                job("late", 5, 1490, 1600, 1700)]
        row = plh.analyse(MERGE, PR, jobs)
        self.assertEqual(row["landable"], T0 + 100)

    def test_first_green_counts_and_a_red_first_try_is_marked(self):
        jobs = [job("route", 1, 0, 30, 100), job("test", 1, 100, 110, 400, "failure"),
                job("test", 1, 410, 420, 800), job("test", 1, 900, 910, 1200)]
        row = plh.analyse(MERGE, PR, jobs)
        self.assertEqual(row["landable"], T0 + 800)
        self.assertTrue(row["crit_had_red"])

    def test_the_land_ask_splits_the_authors_time_from_cis(self):
        pr = dict(PR, timelineItems={"nodes": [
            {"__typename": "LabeledEvent", "createdAt": iso(T0 + 300), "label": {"name": "other"}},
            {"__typename": "LabeledEvent", "createdAt": iso(T0 + 600), "label": {"name": "ready-to-land"}},
            {"__typename": "LabeledEvent", "createdAt": iso(T0 + 1600), "label": {"name": "ready-to-land"}}]})
        jobs = [job("route", 1, 10, 40, 100), job("route", 2, 630, 640, 700), job("full", 2, 700, 760, 1000)]
        row = plh.analyse(MERGE, pr, jobs)
        self.assertEqual((row["ask"], row["ask_kind"]), (T0 + 600, "label"))  # the label after the merge is not it
        seg = plh.segments(row)
        self.assertEqual(seg["author: push to land ask (not CI)"], 10.0)
        self.assertEqual(seg["workflow start: land ask (or push) to the critical run's first job"], 0.5)
        self.assertEqual(seg["run: pr router / full"], 4.0)
        self.assertAlmostEqual(sum(seg.values()), 25.0, delta=0.3)

    def test_a_status_after_every_job_is_what_the_head_waited_on(self):
        commit = dict(PR["commits"]["nodes"][0]["commit"], status={"contexts": [
            {"context": "cmux/ios-fast", "state": "SUCCESS", "createdAt": iso(T0 + 1300)},
            {"context": "next-autoland / queue", "state": "SUCCESS", "createdAt": iso(T0 + 1400)},
            {"context": "cmux/land-tier", "state": "PENDING", "createdAt": iso(T0 + 1450)}]})
        pr = dict(PR, commits={"nodes": [{"commit": commit}]})
        row = plh.analyse(MERGE, pr, [job("route", 1, 10, 40, 100), job("test", 1, 100, 110, 400)])
        self.assertEqual((row["landable"], row["last_status"]), (T0 + 1300, "cmux/ios-fast"))
        seg = plh.segments(row)
        self.assertEqual(seg["status after every job: cmux/ios-fast"], 15.0)
        self.assertEqual(seg["landable to merged (merge tooling)"], 3.3)
        self.assertAlmostEqual(sum(seg.values()), 25.0, delta=0.3)

    def test_merge_time_fast_gates_dispatches_are_counted_by_pr(self):
        d = [job("fast gates", 7, 1000, 1010, 1300, workflow="cmux-next fast gates pr=1"),
             job("post", 7, 1300, 1305, 1320, workflow="cmux-next fast gates pr=1"),
             job("fast gates", 8, 1400, 1410, 1450, workflow="cmux-next fast gates pr=1"),
             job("fast gates", 9, 1600, 1610, 1700, workflow="cmux-next fast gates pr=1")]  # after the merge
        row = plh.analyse(MERGE, PR, [job("route", 1, 10, 40, 100)], d)
        self.assertEqual((row["fast_dispatches"], row["first_dispatch"]), (2, T0 + 1000))
        self.assertEqual(row["fast_dispatch_min"], 6.2)
        self.assertEqual(plh.DISPATCH.match("cmux-next fast gates pr=70404").group(1), "70404")
        self.assertIsNone(plh.DISPATCH.match("cmux-next fast gates"))

    def test_head_with_no_jobs_is_reported_not_guessed(self):
        row = plh.analyse(MERGE, PR, [])
        self.assertIsNone(row["landable"])
        self.assertEqual(row["cause"], "no jobs in the feed for the head")


class Report(unittest.TestCase):
    def test_distributions_and_slowest_cause(self):
        rows = []
        for i in range(10):
            m = dict(MERGE, pr=i, merged=T0 + 1500 + i * 600)
            rows.append(plh.analyse(m, dict(PR, number=i), [job("route", 1, 10, 40, 100),
                                                          job("compile", 1, 100, 160, 700)]))
        rep = plh.report(rows)
        self.assertEqual(rep["measured"], 10)
        self.assertEqual(rep["overall"]["push_to_first_runner"]["p50"], 0.7)  # the suite at T0, the first start at +40 s
        self.assertEqual(rep["slowest"][0]["pr"], 9)
        self.assertEqual(rep["slowest"][0]["cause"], "landable to merged (merge tooling)")
        self.assertIn("S (<50 lines)", rep["by_size"])
        self.assertIn("## The 20 slowest", plh.markdown(rep))

    def test_percentiles(self):
        self.assertEqual(plh.pct([1, 2, 3, 4], 50), 2.5)
        self.assertIsNone(plh.pct([], 90))


if __name__ == "__main__":
    unittest.main()
