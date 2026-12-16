"""A `fast gates` red that is a runner's trouble, or whose status names no base, is unknown, never the change's own.

cmux#79592 at 5d6f10dd (2026-12-10): run 48645617930's `fast gates` job died of "OSError: [Errno 28] No space left on
device" in its crash ratchet; the land stopped as own_red ("the pull request's own"). A status that names no base
(blank or malformed) says nothing of the merge the gates ran on, and was refused the same way. Run:
python3 -I cmux/tests/test_base_red_fast_gates_runner_trouble.py -v
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import base_red_excuse as excuse  # noqa: E402

JOB = {"conclusion": "failure", "run_id": 48645617930, "id": 149524899675}
LOG_79592 = "\n".join([
    "2026-12-10T21:50:01.0000000Z ##[group]crash ratchet",
    "2026-12-10T21:50:02.0000000Z OSError: [Errno 28] No space left on device",
    "2026-12-10T21:50:03.0000000Z ##[error]crash ratchet failed on the merge with base "
    "2f2472b108f2366eea9fc59aa4fe2b1d99a4b90d",
    "2026-12-10T21:50:04.0000000Z fast gates: crash ratchet failed",
]) + "\n"


class RunnerTroubleIsUnknown(unittest.TestCase):
    def test_79592_a_full_runner_disk_is_not_the_changes_own_red(self):
        said = excuse.fast_gates_job_red("fast gates", JOB, LOG_79592)
        self.assertIsNotNone(said)
        self.assertNotIn("pull request's own", said)
        self.assertIn("unknown", said)
        self.assertIn("run the fast gates again", said)

    def test_a_real_gate_failure_is_still_the_changes_own(self):
        log = LOG_79592.replace("OSError: [Errno 28] No space left on device", "error: a real gate error")
        self.assertIn("pull request's own", excuse.fast_gates_job_red("fast gates", JOB, log))

    def test_no_log_keeps_the_old_refusal(self):
        self.assertIn("pull request's own", excuse.fast_gates_job_red("fast gates", JOB))


class _Github:
    def json(self, path):
        return {"statuses": [dict(self.status)]}


class BlankBaseIsUnknown(unittest.TestCase):
    def refusal(self, description):
        github = _Github()
        github.status = {"context": excuse.FAST_GATES_STATUS, "state": "failure", "description": description,
                         "target_url": "https://github.com/o/r/actions/runs/48645617930"}
        with self.assertRaises(excuse.Refused) as caught:
            excuse.status_job("o/r", "a" * 40, excuse.FAST_GATES_STATUS, github, base=None)
        return str(caught.exception)

    def test_a_status_naming_no_base_is_no_verdict_on_the_change(self):
        for description in ("", "base ", "base 2f2472b", "merged with ;"):
            said = self.refusal(description)
            self.assertNotIn("pull request's own", said, description)
            self.assertIn("unknown", said, description)

    def test_a_status_naming_its_base_is_still_the_changes_own(self):
        self.assertIn("pull request's own", self.refusal("base " + "b" * 40))


if __name__ == "__main__":
    unittest.main()
