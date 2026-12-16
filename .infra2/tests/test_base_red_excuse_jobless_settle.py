"""base_red_excuse keeps a completed jobless run's empty job list (cmux#78924, 2026-12-10). A workflow's push runs can
end `failure` before any job starts; settle kept only a list with jobs in it, so every judgement that walked the
base's runs read each such run's jobs live again, until the host's read budget ran out and landings stalled on
unreadable judgments. Its empty list is now kept for the attempt the run's state names; a run that completed just now
(a listing can lag) or was re-run since is read live."""
import os
import sys
import tempfile
import time
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

REPO = "manaflow-ai/cmux"
ROUTE = f"repos/{REPO}/actions/runs/20/jobs?filter=all&per_page=100"
EMPTY = [{"total_count": 0, "jobs": []}]


class JoblessSettle(unittest.TestCase):

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        patch = unittest.mock.patch.dict(os.environ, {bre.JOBS_CACHE_ENV: folder.name})
        patch.start()
        self.addCleanup(patch.stop)
        self.run_record = {"id": 20, "status": "completed", "conclusion": "failure", "run_attempt": 1,
                           "updated_at": "2026-12-06T12:45:56Z"}
        now = unittest.mock.patch.object(bre, "run_now", lambda repo, run: self.run_record)
        now.start()
        self.addCleanup(now.stop)

    def test_a_completed_jobless_run_keeps_its_empty_job_list(self):
        bre.settle(ROUTE, EMPTY)
        self.assertEqual(bre.settled_answer(ROUTE), EMPTY)

    def test_a_run_re_run_since_reads_live(self):
        bre.settle(ROUTE, EMPTY)
        self.run_record = dict(self.run_record, run_attempt=2, updated_at="2026-12-07T00:00:00Z")
        self.assertIs(bre.settled_answer(ROUTE), bre.NOT_KEPT)

    def test_a_run_completed_just_now_is_not_kept_empty(self):
        self.run_record = dict(self.run_record, updated_at=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
        bre.settle(ROUTE, EMPTY)
        self.assertIs(bre.settled_answer(ROUTE), bre.NOT_KEPT)


if __name__ == "__main__":
    unittest.main()
