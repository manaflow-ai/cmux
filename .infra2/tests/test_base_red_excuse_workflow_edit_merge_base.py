#!/usr/bin/env python3
"""base_red_excuse: a PR-only job of a workflow the PR changes is judged against the same failed tests at the PR's
merge-base on cmux-ci (workflow_edit_base_verdict, merge_base_tests.py), never excused blind and never refused blind.

hq#54852 at 44900e54 (2026-12-11) edits only .github/workflows/blob-size-check.yml, a path skills-tests.yml names; its
'Fleet rule lints' (job 150270314994) failed tools/test_unbounded_calls_lint.py's ratchet, red on main too, and was
refused "this PR changes the workflow's files ..., so its red is its own" (hq#54543 the same)."""
from __future__ import annotations

import json
import os
import sys
import tempfile
import time
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402
import merge_base_tests as mbt  # noqa: E402

REPO, NAME = "manaflow-ai/cmuxterm-hq", "Fleet rule lints"
HEAD, MERGE_BASE = "4" * 40, "b" * 40
EDITED = "this PR changes the workflow's files (.github/workflows/blob-size-check.yml), so its red is its own"
CHANGED = {".github/workflows/blob-size-check.yml"}
LOG = """2026-12-11T21:02:01Z ======================================================================
2026-12-11T21:02:01Z FAIL: test_no_file_holds_more_unbounded_calls_than_its_ratchet (__main__.TreeTests.test_no_file_holds_more_unbounded_calls_than_its_ratchet)
2026-12-11T21:02:01Z ----------------------------------------------------------------------
2026-12-11T21:02:01Z Traceback (most recent call last):
2026-12-11T21:02:01Z   File "/home/runner/work/cmuxterm-hq/cmuxterm-hq/tools/test_unbounded_calls_lint.py", line 34, in test_no_file_holds_more_unbounded_calls_than_its_ratchet
2026-12-11T21:02:01Z     self.assertEqual(over, [])
2026-12-11T21:02:01Z AssertionError: Lists differ
2026-12-11T21:02:01Z ::error title=Fleet rule lints::19-unbounded_calls_lint failed
"""
TESTS = {"tools/test_unbounded_calls_lint.py": ["TreeTests.test_no_file_holds_more_unbounded_calls_than_its_ratchet"]}
BASE_FAILED = {"test_unbounded_calls_lint": ["TreeTests.test_no_file_holds_more_unbounded_calls_than_its_ratchet"]}


class Evidence:
    def __init__(self, merge_base=MERGE_BASE):
        self.mb = merge_base

    def merge_base(self, sha):
        return self.mb


def reader(word, failed=None, calls=None):
    def read(repo, sha, tests):
        if calls is not None:
            calls.append((repo, sha, tests))
        return word, "cmux-ci job 77 at " + sha[:12], failed or {}
    return read


def verdict(read, text=LOG, changed=CHANGED, evidence=None):
    return bre.workflow_edit_base_verdict(REPO, NAME, HEAD, changed, text, evidence or Evidence(), EDITED, read)


class WorkflowEditMergeBase(unittest.TestCase):
    def test_the_same_test_red_at_the_merge_base_is_the_bases(self):
        calls = []
        ok, line = verdict(reader("fail", BASE_FAILED, calls))
        self.assertTrue(ok, line)
        self.assertIn("merge-base bbbbbbbbbbbb", line)
        self.assertEqual(calls, [(REPO, MERGE_BASE, TESTS)])

    def test_a_merge_base_that_passes_makes_the_red_its_own(self):
        with self.assertRaises(bre.Refused) as got:
            verdict(reader("pass"))
        self.assertIn("pass at the merge-base", str(got.exception))

    def test_a_test_the_merge_base_does_not_fail_is_its_own(self):
        with self.assertRaises(bre.Refused):
            verdict(reader("fail", {"test_unbounded_calls_lint": ["TreeTests.test_other"]}))

    def test_no_receipt_yet_is_no_verdict_and_keeps_the_refusal(self):
        ok, line = verdict(reader("none"))
        self.assertFalse(ok)
        self.assertTrue(line.startswith(EDITED), line)
        self.assertIn("next check", line)

    def test_a_pr_that_changes_the_failing_test_is_never_excused(self):
        calls = []
        ok, line = verdict(reader("fail", BASE_FAILED, calls),
                           changed=CHANGED | {"tools/test_unbounded_calls_lint.py"})
        self.assertFalse(ok)
        self.assertEqual(calls, [])

    def test_a_log_with_no_python_test_is_no_verdict(self):
        calls = []
        ok, line = verdict(reader("fail", BASE_FAILED, calls), text="error: exit 2\n")
        self.assertFalse(ok)
        self.assertTrue(line.startswith(EDITED), line)
        self.assertEqual(calls, [])

    def test_no_merge_base_is_no_verdict(self):
        ok, _ = verdict(reader("fail", BASE_FAILED), evidence=Evidence(merge_base=""))
        self.assertFalse(ok)

    def test_the_peer_rule_hands_a_workflow_edit_to_the_merge_base(self):
        self.assertIn("text", bre.other_pr_peer_verdict.__code__.co_varnames)
        self.assertIn("evidence", bre.other_pr_peer_verdict.__code__.co_varnames)


class MergeBaseTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        patcher = unittest.mock.patch.dict(os.environ, {mbt.RECEIPT_ENV: self.tmp.name, mbt.ENABLE_ENV: ""})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self.tmp.cleanup)

    def test_failed_tests_reads_the_header_and_its_workspace_frame(self):
        self.assertEqual(mbt.failed_tests(LOG), TESTS)

    def test_command_runs_each_test_from_its_folder(self):
        script = mbt.command(TESTS)
        self.assertIn("set -o pipefail", script)
        self.assertIn("(cd tools && python3 -m unittest -v test_unbounded_calls_lint.TreeTests."
                      "test_no_file_holds_more_unbounded_calls_than_its_ratchet) || rc=1", script)

    def test_a_read_with_no_receipt_starts_one_run_once(self):
        started = []
        popen = lambda argv, **kw: started.append(argv)  # noqa: E731
        word, why, _ = mbt.read(REPO, MERGE_BASE, TESTS, now=1000.0, popen=popen)
        self.assertEqual((word, why), ("none", "its cmux-ci run started now"))
        word, why, _ = mbt.read(REPO, MERGE_BASE, TESTS, now=1010.0, popen=popen)
        self.assertEqual(word, "none")
        self.assertEqual(len(started), 1)
        self.assertIn("--sha", started[0])

    def test_a_receipt_is_the_verdict(self):
        script = mbt.command(TESTS)
        receipt = {"repo": REPO, "sha": MERGE_BASE, "command": script, "verdict": "FAILURE",
                   "failed": BASE_FAILED, "ci_job": "77", "at": time.time()}
        Path(self.tmp.name, f"{mbt.key(REPO, MERGE_BASE, script)}.json").write_text(json.dumps(receipt))
        self.assertEqual(mbt.read(REPO, MERGE_BASE, TESTS, popen=None)[0::2], ("fail", BASE_FAILED))

    def test_run_writes_the_receipt_from_cmux_ci(self):
        out = ("test_no_file_holds_more_unbounded_calls_than_its_ratchet "
               "(test_unbounded_calls_lint.TreeTests.test_no_file_holds_more_unbounded_calls_than_its_ratchet)"
               " ... FAIL\nFAIL: test_no_file_holds_more_unbounded_calls_than_its_ratchet "
               "(test_unbounded_calls_lint.TreeTests.test_no_file_holds_more_unbounded_calls_than_its_ratchet)\n")

        class Got:
            def __init__(self, rc, stdout="", stderr=""):
                self.returncode, self.stdout, self.stderr = rc, stdout, stderr

        def runner(argv, **_):
            return Got(0) if argv[0] == "git" else Got(1, out, "cmux-ci test: FAILURE job=j1\n")
        script = mbt.command(TESTS)
        self.assertEqual(mbt.run(REPO, MERGE_BASE, script, checkout=Path(self.tmp.name), runner=runner), 1)
        self.assertEqual(mbt.read(REPO, MERGE_BASE, TESTS, popen=None)[0::2], ("fail", BASE_FAILED))


if __name__ == "__main__":
    unittest.main()
