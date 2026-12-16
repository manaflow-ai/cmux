import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

REPO = "manaflow-ai/cmux"


class ExpandedMatrixSupersedesItsCancelledTemplate(unittest.TestCase):
    """cmux#85468 at 03f2c233 (2026-12-16): run 49773880894 attempt 1 was cancelled with the matrix job still named by
    its template ('ios-simulator'); attempt 3 ran it expanded ('ios-simulator (iphone)', '(ipad)') and passed. The
    template name ran in no later attempt, so last_real_jobs kept it, cancelled, and land_judge named a rerun GitHub
    refuses. A cancelled job of an older attempt whose expansion passed in the newest attempt is superseded."""

    class Stub:
        def __init__(self, jobs):
            self.jobs = jobs

        def json(self, route, *, paginate=False):
            return [{"jobs": [dict(job) for job in self.jobs]}]

    def jobs(self, *, expanded):
        old = [{"id": 1, "name": "runner", "run_attempt": 1, "conclusion": "success"},
               {"id": 2, "name": "ios-simulator", "run_attempt": 1, "conclusion": "cancelled"}]
        new = [{"id": 3, "name": "runner", "run_attempt": 3, "conclusion": "success"}]
        if expanded:
            new += [{"id": 4, "name": "ios-simulator (iphone)", "run_attempt": 3, "conclusion": expanded},
                    {"id": 5, "name": "ios-simulator (ipad)", "run_attempt": 3, "conclusion": "success"}]
        return old + new

    def names(self, jobs):
        return {job["name"] for job in bre.last_real_jobs(REPO, 7, self.Stub(jobs))}

    def test_a_cancelled_template_whose_expansion_passed_is_dropped(self):
        self.assertNotIn("ios-simulator", self.names(self.jobs(expanded="success")))

    def test_a_cancelled_job_with_no_expansion_stays(self):
        self.assertIn("ios-simulator", self.names(self.jobs(expanded=None)))

    def test_a_cancelled_template_whose_expansion_failed_stays(self):
        self.assertIn("ios-simulator", self.names(self.jobs(expanded="failure")))
