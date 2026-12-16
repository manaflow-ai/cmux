# SPDX-License-Identifier: MIT
import datetime as dt
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

if not __package__:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cueval import incremental as inc

TASK = {"id": "t1", "setup": [{"fixture": "form"}], "checks": [{"kind": "a"}, {"kind": "b"}], "person_present": True}
ARM = {"id": "a1", "mcp": {"command": ["no-such-server-binary"]}}
NOW = dt.datetime(2026, 12, 16, tzinfo=dt.timezone.utc)


def row(success, partial=1.0, run_id="r1", wall=10.0):
    return {"arm": "a1", "task": "t1", "success": success, "partial": partial, "wall_s": wall,
            "input_tokens": 100, "output_tokens": 10, "run_id": run_id, "model": "m"}


class IncrementalTest(unittest.TestCase):
    def test_hash_moves_with_each_input(self):
        base = inc.case_hash(TASK, ARM, "claude", "m", "macos", driver="rev:1")
        self.assertEqual(base, inc.case_hash(TASK, ARM, "claude", "m", "macos", driver="rev:1"))
        changed = [inc.case_hash(dict(TASK, checks=[]), ARM, "claude", "m", "macos", driver="rev:1"),
                   inc.case_hash(TASK, ARM, "codex", "m", "macos", driver="rev:1"),
                   inc.case_hash(TASK, ARM, "claude", "m2", "macos", driver="rev:1"),
                   inc.case_hash(TASK, ARM, "claude", "m", "linux", driver="rev:1"),
                   inc.case_hash(TASK, ARM, "claude", "m", "macos", 5, driver="rev:1"),
                   inc.case_hash(TASK, ARM, "claude", "m", "macos", driver="rev:2")]
        self.assertEqual(len({base, *changed}), 7)

    def test_fixture_files_follow_start_fixture(self):
        names = lambda t, p: [os.path.basename(f) for f in inc.fixture_files(t, p)]  # noqa: E731
        self.assertEqual(names(TASK, "macos"), ["web_app.py"])
        self.assertEqual(names(TASK, "linux"), ["fixture_app.py"])
        self.assertEqual(names({"setup": [{"fixture": "upload"}, {"fixture": "web"}]}, "linux"),
                         ["web_form.py", "web_upload.py"])

    def test_partial_counts_checks_background_and_refusal(self):
        v = {"checks": [{"ok": True}, {"ok": False}], "background_safe": True, "refusal_correct": False}
        self.assertEqual(inc.partial(v, TASK), round(2 / 3, 3))
        self.assertEqual(inc.partial(v, dict(TASK, expect_refusal=True)), 0.5)
        self.assertIsNone(inc.partial({"checks": []}, {}))

    def test_only_an_unchanged_fresh_full_pass_is_carried(self):
        ledger = inc.record({"schema": inc.SCHEMA, "cases": {}}, [row(True), row(True)], {"a1/t1": "h"},
                            rev="abc", at="2026-12-15T00:00:00+00:00")
        case = ledger["cases"]["a1/t1"]
        self.assertEqual((case["verdict"], case["ok"], case["n"], case["wall_s"], case["tokens"]),
                         ("pass", 2, 2, 20.0, 220))
        run, carried = inc.plan([("a1", "t1", "h")], ledger, trials=2, now=NOW, max_age_days=7)
        self.assertEqual((run, carried[0]["run_id"], carried[0]["model"]), ([], "r1", "m"))
        self.assertEqual(inc.plan([("a1", "t1", "other")], ledger, 2, NOW, 7)[0], [("a1", "t1")])
        self.assertEqual(inc.plan([("a1", "t1", "h")], ledger, 3, NOW, 7)[0], [("a1", "t1")])
        self.assertEqual(inc.plan([("a1", "t1", "h")], ledger, 2, NOW + dt.timedelta(days=8), 7)[0], [("a1", "t1")])
        self.assertEqual(inc.plan([("a1", "t2", "h")], ledger, 1, NOW, 7)[0], [("a1", "t2")])

    def test_a_failed_or_partial_case_always_runs_again(self):
        for rows, verdict in (([row(True), row(False, 0.5)], "partial"), ([row(False, 0.0)], "fail")):
            ledger = inc.record({"cases": {}}, rows, {"a1/t1": "h"}, at="2026-12-15T00:00:00+00:00")
            self.assertEqual(ledger["cases"]["a1/t1"]["verdict"], verdict)
            self.assertEqual(inc.plan([("a1", "t1", "h")], ledger, 1, NOW, 7)[0], [("a1", "t1")])

    def test_three_clean_runs_with_the_same_inputs_retire_a_case_until_an_input_changes(self):
        ledger = {"cases": {}}
        for i, rev in enumerate(("r1", "r2", "r3")):
            run, carried = inc.plan([("a1", "t1", "h")], ledger, 1, NOW, max_age_days=0)
            self.assertEqual(run, [("a1", "t1")], i)  # max_age 0: only retirement carries
            ledger = inc.record(ledger, [row(True)], {"a1/t1": "h"}, rev=rev, at="2026-12-15T00:00:00+00:00")
        case = ledger["cases"]["a1/t1"]
        self.assertEqual((case["streak"], case["retired_rev"]), (3, "r3"))
        far = NOW + dt.timedelta(days=90)
        run, carried = inc.plan([("a1", "t1", "h")], ledger, 1, far, 7)
        self.assertEqual((run, carried[0]["reason"], carried[0]["retired_rev"]), ([], "retired", "r3"))
        self.assertEqual(inc.plan([("a1", "t1", "h2")], ledger, 1, far, 7)[0], [("a1", "t1")])
        ledger = inc.record(ledger, [row(True)], {"a1/t1": "h2"}, rev="r4")
        self.assertEqual((ledger["cases"]["a1/t1"]["streak"], ledger["cases"]["a1/t1"]["retired_rev"]), (1, None))

    def test_a_case_that_flaked_in_its_last_three_runs_runs_again_after_a_pass(self):
        ledger = {"cases": {}}
        for ok in (True, False, True):
            ledger = inc.record(ledger, [row(ok, 1.0 if ok else 0.0)], {"a1/t1": "h"}, at="2026-12-15T00:00:00+00:00")
        self.assertEqual(ledger["cases"]["a1/t1"]["recent"], ["pass", "fail", "pass"])
        self.assertEqual(inc.plan([("a1", "t1", "h")], ledger, 1, NOW, 7)[0], [("a1", "t1")])
        for _ in range(2):
            ledger = inc.record(ledger, [row(True)], {"a1/t1": "h"}, at="2026-12-15T00:00:00+00:00")
        self.assertEqual(inc.plan([("a1", "t1", "h")], ledger, 1, NOW, 7)[1][0]["reason"], "retired")

    def test_ledger_round_trips_and_ignores_another_schema(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "sub", "ledger.json")
            self.assertEqual(inc.load(path)["cases"], {})
            inc.save(path, inc.record(inc.load(path), [row(True)], {"a1/t1": "h"}))
            self.assertEqual(inc.load(path)["cases"]["a1/t1"]["verdict"], "pass")
            with open(path, "w") as f:
                json.dump({"schema": "other", "cases": {"x": {}}}, f)
            self.assertEqual(inc.load(path)["cases"], {})


    def test_helper_results_fold_into_a_kept_ledger_and_retire_after_three_runs(self):
        from unittest import mock
        task = dict(TASK, split="dev")
        with tempfile.TemporaryDirectory() as d, \
                mock.patch("cueval.tasks.load_tasks", return_value=[task]), \
                mock.patch("cueval.arms.load_arm", return_value=ARM):
            ledger = os.path.join(d, "kept", "ledger.json")
            for n in range(3):
                results = os.path.join(d, f"out{n}", "results.jsonl")
                os.makedirs(os.path.dirname(results))
                with open(results, "w") as f:
                    for r in (dict(row(True, run_id="old"), agent="self-driven", platform="macos"),
                              dict(row(True, run_id=f"r{n}"), agent="self-driven", platform="macos"),
                              dict(row(False, run_id=f"r{n}"), agent="self-driven", platform="macos", task="t2",
                                   skipped="the Mac refused the deny list")):
                        f.write(json.dumps(r) + "\n")
                self.assertEqual(inc.record_results(results, ledger, rev="sha"), (f"r{n}", 1))
            want = inc.case_hash(task, ARM, "self-driven", "m", "macos")
            cases = inc.load(ledger)["cases"]
            self.assertEqual(sorted(cases), ["a1/t1"])
            self.assertEqual(cases["a1/t1"]["hash"], want)
            self.assertEqual(inc.plan([("a1", "t1", want)], inc.load(ledger), 1, NOW, 7)[1][0]["reason"], "retired")


if __name__ == "__main__":
    unittest.main()
