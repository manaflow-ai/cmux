#!/usr/bin/env python3
"""mainline-bench.py: rows, history, trend and alarms, backfill planning, and the whole loop on a throwaway git repo:
a store on disk, a virtual week of merges, change-point detection over the stored series, and a bisect through real
worktrees that names the culprit commit and its PR. No network, no app; a few seconds."""
import datetime as dt
import importlib.util
import json
import os
import random
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("mainline_bench", HERE.parent / "mainline-bench.py")
mb = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(mb)
cp = mb.cp

CLASS = "linux-x86_64-8cpu-test"


def row(sha, value, metric="m", bench="suite:s", at="2026-12-10T00:00:00Z", **kw):
    return {"bench": bench, "metric": metric, "value": value, "sha": sha, "class": CLASS, "at": at, "unit": "ms",
            "better": "lower", "n": 5, **kw}


class Rows(unittest.TestCase):
    def test_area_rows_keep_medians_and_skip_failures(self):
        results = [{"cmd": "bun bench/a.ts", "areas": ["Diff view"], "status": "ok", "repeats_s": [1.0, 3.0, 2.0, 2.2, 1.9]},
                   {"cmd": "bun bench/b.ts", "areas": ["Chat"], "status": "error", "repeats_s": []}]
        rows = mb.area_rows(results, "a" * 40, CLASS, "t")
        self.assertEqual(len(rows), 1)
        r = rows[0]
        self.assertEqual((r["bench"], r["value"], r["n"], r["p95"]), ("area:diff-view", 2.0, 5, 3.0))
        self.assertTrue(r["metric"].startswith("bun-bench-a-ts-"))

    def test_suite_rows_drop_nonfinite_and_bad_lines(self):
        lines = ['{"metric": "x", "value": 1.5, "n": 5, "unit": "ms"}', 'not json', '{"metric": "y", "value": NaN}',
                 '{"metric": "z", "value": "fast"}', '{"metric": "w", "value": 2, "better": "higher"}']
        rows = mb.suite_rows({"name": "cdp"}, lines, "a" * 40, CLASS, "t")
        self.assertEqual([(r["metric"], r["value"], r["better"]) for r in rows],
                         [("x", 1.5, "lower"), ("w", 2.0, "higher")])
        self.assertEqual(rows[0]["bench"], "suite:cdp")


class Detect(unittest.TestCase):
    def test_series_orders_by_commit_and_merges_remeasures(self):
        order = ["a" * 40, "b" * 40, "c" * 40]
        rows = [row(order[2], 9), row(order[0], 1), row(order[0], 3), row("d" * 40, 7)]
        pts = mb.series(rows, order)["suite:s/m"]
        self.assertEqual([(p["sha"][0], p["value"], p["n"]) for p in pts], [("a", 2, 10), ("c", 9, 5)])

    def test_trend_names_the_pr_and_lists_wins(self):
        order = [f"{i:040x}" for i in range(30)]
        vals = [100.0] * 12 + [60.0] * 18
        rng = random.Random(1)
        rows = [row(order[i], v * (1 + rng.gauss(0, 0.02))) for i, v in enumerate(vals)]
        subjects = {order[12]: "Cache the parse (#84256)"}
        doc = mb.trend(rows, order, CLASS, "now", subjects)
        ch = doc["rows"]["suite:s/m"]["changes"]
        self.assertEqual([(c["kind"], c["sha"], c.get("pr")) for c in ch], [("win", order[12], 84256)])
        self.assertEqual(doc["schema"], "perf-trend/v1")

    def test_higher_is_better_metric(self):
        order = [f"{i:040x}" for i in range(20)]
        rows = [row(order[i], (50 if i < 10 else 30) + (i % 3) * 0.1, better="higher") for i in range(20)]
        ch = mb.trend(rows, order, CLASS, "now")["rows"]["suite:s/m"]["changes"]
        self.assertEqual([c["kind"] for c in ch], ["regression"])

    def test_alarms_wait_for_the_window_and_skip_handled(self):
        order = [f"{i:040x}" for i in range(20)]
        rows = [row(order[i], 10 + (i % 2) * 0.1 if i < 12 else 20 + (i % 2) * 0.1) for i in range(15)]
        doc = mb.trend(rows, order, CLASS, "now")
        found = mb.alarms(doc, set(), order)
        self.assertEqual(len(found), 1)
        a = found[0]
        self.assertEqual((a["sha"], a["window"]), (order[12], [order[10], order[14]]))
        self.assertEqual(mb.alarms(doc, {f"suite:s/m@{order[12]}"}, order), [])
        # one point short of the window's bad end: not yet
        doc = mb.trend(rows[:14], order, CLASS, "now")
        self.assertEqual(mb.alarms(doc, set(), order), [])


class Store(unittest.TestCase):
    def test_store_appends_to_the_day_and_is_idempotent(self):
        with tempfile.TemporaryDirectory() as d:
            src, into = Path(d, "src"), Path(d, "into")
            rel = mb.day_path(CLASS, "2026-12-10")
            (src / rel).parent.mkdir(parents=True)
            (src / rel).write_text(json.dumps(row("a" * 40, 1)) + "\n")
            rows = Path(d, "rows.jsonl")
            rows.write_text(json.dumps(row("b" * 40, 2)) + "\n" + json.dumps(row("a" * 40, 1)) + "\n")
            args = mb.main(["store", "--rows", str(rows), "--into", str(into), "--from", str(src)])
            self.assertEqual(args, 0)
            got = mb.parse_rows((into / rel).read_text())
            self.assertEqual(sorted(r["sha"][0] for r in got), ["a", "b"])


class Culprits(unittest.TestCase):
    NOW = dt.datetime(2026, 12, 15, 12, tzinfo=dt.timezone.utc)

    def at(self, hours_ago):
        return (self.NOW - dt.timedelta(hours=hours_ago)).isoformat().replace("+00:00", "Z")

    def test_a_bisect_holds_its_alarm_until_it_goes_stale(self):
        culprits = [{"alarm": "a@1", "status": "bisecting", "at": self.at(1)},
                    {"alarm": "b@2", "status": "bisecting", "at": self.at(mb.BISECT_HOLD_H + 1)},
                    {"alarm": "c@3", "status": "culprit", "at": self.at(200)},
                    {"alarm": "d@4", "status": "bisecting", "at": "garbage"}, "junk"]
        self.assertEqual(mb.handled_alarms(culprits, self.NOW), {"a@1", "c@3"})

    def test_a_result_replaces_its_bisecting_entry_and_old_ones_go(self):
        old = [{"alarm": "a@1", "status": "bisecting", "at": self.at(1)},
               {"alarm": "z@9", "status": "within noise", "at": self.at(24 * (mb.CULPRITS_KEEP_D + 1))}]
        new = [{"alarm": "a@1", "status": "culprit", "at": self.at(0), "nominee": {"pr": 7}}]
        merged = mb.merge_culprits(old, new, self.NOW)
        self.assertEqual([(c["alarm"], c["status"]) for c in merged], [("a@1", "culprit")])

    def test_alarm_carries_the_area_command(self):
        order = [f"{i:040x}" for i in range(30)]
        rnd = random.Random(3)
        rows = [row(sha, (1.0 if i < 15 else 1.5) * (1 + rnd.gauss(0, 0.01)), bench="area:x", cmd="bun bench/x.ts")
                for i, sha in enumerate(order)]
        doc = mb.trend(rows, order, CLASS, "t")
        found = mb.alarms(doc, set(), order)
        self.assertEqual(len(found), 1)
        self.assertEqual(found[0]["cmd"], "bun bench/x.ts")


class Backfill(unittest.TestCase):
    def test_one_commit_per_slot_newest_in_slot_skipping_measured(self):
        now = dt.datetime(2026, 12, 15, tzinfo=dt.timezone.utc)
        order = [(f"{i:040x}", (now - dt.timedelta(days=8) + dt.timedelta(minutes=30 * i)).isoformat())
                 for i in range(8 * 48)]
        plan = mb.backfill_plan(order, set(), 7, 6, now)
        self.assertEqual(len(plan), 28)
        self.assertEqual(plan[-1], order[-1][0])
        have = set(plan[:5])
        self.assertEqual(mb.backfill_plan(order, have, 7, 6, now), plan[5:])


def git(repo, *args, **kw):
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True, **kw).stdout


class WholeLoop(unittest.TestCase):
    """A repo whose suite reads its cost from a file: 60 merges, merge 41 (PR #4141) makes it 40 % slower. The tip is
    measured every 6th merge into a store on disk; detect finds the change; bisect walks real worktrees and names
    merge 41 and its PR."""

    def test_measure_detect_bisect(self):
        with tempfile.TemporaryDirectory() as d:
            repo = Path(d, "repo")
            repo.mkdir()
            git(repo, "init", "-q", "-b", "main")
            git(repo, "config", "user.email", "t@example.com")
            git(repo, "config", "user.name", "t")
            reg = {"schema": mb.SCHEMA, "suites": [{
                "name": "cost", "where": "linux", "out": "out.jsonl", "timeout_s": 30,
                # the median of 5 noisy runs of the cost in cost.txt (seeded by the run count: no clock, no randomness)
                "cmd": "python3 -c \"import json,os,random,statistics;c=float(open('cost.txt').read());"
                       "r=random.Random(int(os.environ.get('RUN','0')));"
                       "v=statistics.median(c*(1+r.gauss(0,0.05)) for _ in range(5));"
                       "open('out.jsonl','w').write(json.dumps({'metric':'cost','value':v,'n':5,'unit':'ms'}))\""}]}
            (repo / "scripts/cmux-next").mkdir(parents=True)
            (repo / "scripts/cmux-next/mainline-bench.json").write_text(json.dumps(reg))
            shas = []
            for i in range(60):
                (repo / "cost.txt").write_text(str(140 if i >= 41 else 100))
                (repo / f"f{i}").write_text(str(i))
                git(repo, "add", "-A")
                git(repo, "commit", "-q", "-m", f"change {i} (#{4100 + i})")
                shas.append(git(repo, "rev-parse", "HEAD").strip())
            store = Path(d, "store")
            counter = {"n": 0}

            def measure_tip(i):
                git(repo, "checkout", "-q", shas[i])
                counter["n"] += 1
                os.environ["RUN"] = str(counter["n"])
                out = Path(d, f"rows{i}.jsonl")
                suite = mb.load_registry(repo / "scripts/cmux-next/mainline-bench.json")[0]
                lines, why = mb.run_suite(suite, repo)
                self.assertEqual(why, "")
                at = f"2026-12-1{i // 30}T{(i % 24):02d}:00:00Z"
                out.write_text("".join(json.dumps(r) + "\n" for r in mb.suite_rows(suite, lines, shas[i], CLASS, at)))
                self.assertEqual(mb.main(["store", "--rows", str(out), "--into", str(store), "--from", str(store)]), 0)

            for i in range(5, 60, 3):
                measure_tip(i)
            order_file = Path(d, "order.txt")
            order_file.write_text("".join(f"{s} change {i} (#{4100 + i})\n" for i, s in enumerate(shas)))
            rows = mb.parse_rows("".join(p.read_text() for p in sorted(store.rglob("*.jsonl"))))
            subjects = {s: f"change {i} (#{4100 + i})" for i, s in enumerate(shas)}
            doc = mb.trend(rows, shas, CLASS, "now", subjects)
            found = mb.alarms(doc, set(), shas)
            self.assertEqual(len(found), 1, doc["rows"])
            alarm = found[0]
            good, bad = (shas.index(s) for s in alarm["window"])
            self.assertTrue(good < 41 <= bad, (good, bad))
            afile, ofile = Path(d, "alarm.json"), Path(d, "culprit.json")
            afile.write_text(json.dumps(alarm))
            git(repo, "checkout", "-q", shas[-1])
            self.assertEqual(mb.main(["bisect", "--alarm", str(afile), "--repo", str(repo), "--out", str(ofile),
                                      "--runs", "3", "--max-runs", "5"]), 0)
            got = json.loads(ofile.read_text())
            self.assertEqual(got["result"]["verdict"], "culprit", got)
            self.assertEqual(got["nominee"]["sha"], shas[41])
            self.assertEqual(got["nominee"]["pr"], 4141)
            self.assertEqual(got["nominee"]["kind"], "perf")
            self.assertEqual(got["nominee"]["rows"][0]["name"], "suite:cost/cost")


if __name__ == "__main__":
    unittest.main()
