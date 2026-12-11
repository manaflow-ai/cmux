"""base_red_excuse keeps a RUNNING base run's job list for one retry window (2026-12-10, cmux#78989, cmux#79854).
A search of the base for a job's verdict that reaches the cap says "stopped at its read cap with runs unread" and the
land queue retries it after CUT_RETRY_S. Only a COMPLETED run's job list was kept, so on a busy base whose newest
runs were still going every retry read the same first CALL_JOB_READS lists again and never got further: a loop.
A run's list is keyed by its attempt and updated_at (a run that moved is a new key), so a running run's list may be
kept too, for RUNNING_JOBS_KEEP_SECONDS (longer than CUT_RETRY_S), and the next retry goes on past it."""
import os
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

REPO = "manaflow-ai/cmux"


class Github:
    def __init__(self):
        self.reads = []

    def json(self, route, paginate=False, **_):
        self.reads.append(route)
        return [{"jobs": [{"id": 9, "name": "pr pipeline / linux", "status": "in_progress", "conclusion": None}]}]


class RunningRunsKept(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        env = unittest.mock.patch.dict(os.environ, {bre.JOBS_CACHE_ENV: str(Path(folder.name) / "jobs")})
        env.start()
        self.addCleanup(env.stop)
        self.run = {"id": 77, "status": "in_progress", "conclusion": None, "run_attempt": 1,
                    "updated_at": "2026-12-10T23:00:00Z"}

    def test_a_running_runs_job_list_is_not_read_again_by_the_next_retry(self):
        first, second = Github(), Github()
        bre.base_run_jobs(REPO, dict(self.run), first)
        self.assertEqual(len(first.reads), 1)
        bre.base_run_jobs(REPO, dict(self.run), second)
        self.assertEqual(second.reads, [], "the retry read the running run's list live again")

    def test_a_running_run_that_moved_is_read_again(self):
        bre.base_run_jobs(REPO, dict(self.run), Github())
        moved, github = {**self.run, "updated_at": "2026-12-10T23:05:00Z"}, Github()
        bre.base_run_jobs(REPO, moved, github)
        self.assertEqual(len(github.reads), 1)


if __name__ == "__main__":
    unittest.main()
