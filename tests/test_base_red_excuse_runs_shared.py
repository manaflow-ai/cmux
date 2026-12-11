"""base_red_excuse shares a branch's run lists host-wide for RUNS_SHARE_SECONDS (runs_shared_get): two judgments into
one base within the window list its runs once (2026-12-10: cmux#78725's judgment listed feat-cmux-next's workflow
runs 7 times among 96 gh calls)."""
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

ROUTE = "repos/manaflow-ai/cmux/actions/workflows/123/runs?branch=feat-cmux-next&status=completed&per_page=100"
LIST = {"total_count": 1, "workflow_runs": [{"id": 9, "workflow_id": 123, "status": "completed", "run_attempt": 1,
                                             "updated_at": "2026-12-10T17:00:00Z", "conclusion": "failure"}]}


class Counting(bre.GitHub):
    def __init__(self) -> None:  # noqa: D107  (no gh: live_json is the one read)
        self.reads: list[str] = []

    def live_json(self, route, *, paginate=False, per_page=100):
        self.reads.append(route)
        return LIST


class RunsShared(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        for patch in (mock.patch.object(bre, "jobs_cache", lambda: Path(self.dir.name)),
                      mock.patch.object(bre, "RUNS_SHARE_SECONDS", 120.0)):
            patch.start()
            self.addCleanup(patch.stop)

    def test_two_judgments_within_the_window_list_the_base_runs_once(self) -> None:
        first, second = Counting(), Counting()
        self.assertEqual(first.json(ROUTE), LIST)
        self.assertEqual(second.json(ROUTE), LIST)
        self.assertEqual(len(first.reads) + len(second.reads), 1)

    def test_a_list_older_than_the_window_is_read_again(self) -> None:
        first, second = Counting(), Counting()
        first.json(ROUTE)
        later = time.time() + 121
        with mock.patch.object(bre.time, "time", lambda: later):
            second.json(ROUTE)
        self.assertEqual(len(second.reads), 1)

    def test_off_reads_every_time(self) -> None:
        with mock.patch.object(bre, "RUNS_SHARE_SECONDS", 0.0):
            a, b = Counting(), Counting()
            a.json(ROUTE)
            b.json(ROUTE)
        self.assertEqual(len(a.reads) + len(b.reads), 2)


if __name__ == "__main__":
    unittest.main()
