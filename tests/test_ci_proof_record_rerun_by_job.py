#!/usr/bin/env python3
"""The gate rerun after a new proof record goes by --job alone when gh refuses a run id with --job.

cmux#79028, 2026-12-11: the look's record was posted at 10:14Z (run 48760641012), then `gh run rerun RUN --job JOB`
answered "specify only one of `<run-id>` or `--job`", the gate never reran and cmux/ui-proof sat pending 70+ min.
"""
from __future__ import annotations

import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import proof_record as pr  # noqa: E402

ONE_OF = "specify only one of `<run-id>` or `--job`"


def fake(answers):
    calls = []

    def run(cmd, **_):
        calls.append(cmd)
        code, err = answers.pop(0)
        return subprocess.CompletedProcess(cmd, code, "", err)
    return run, calls


class RerunByJob(unittest.TestCase):
    def test_refused_run_id_reruns_by_job_alone(self):
        run, calls = fake([(1, ONE_OF), (0, "")])
        self.assertEqual(pr.rerun_gate_job("o/r", 1, 2, run=run), "reran")
        self.assertEqual(calls[1], ["gh", "run", "rerun", "--job", "2", "--repo", "o/r"])

    def test_by_job_failure_still_raises(self):
        run, calls = fake([(1, ONE_OF), (1, "HTTP 403")])
        with self.assertRaises(subprocess.CalledProcessError):
            pr.rerun_gate_job("o/r", 1, 2, run=run)
        self.assertEqual(len(calls), 2)

    def test_a_first_try_that_works_is_one_call(self):
        run, calls = fake([(0, "")])
        self.assertEqual(pr.rerun_gate_job("o/r", 1, 2, run=run), "reran")
        self.assertEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()
