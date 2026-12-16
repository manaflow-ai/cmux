"""A run rollup red only because a need under it was cancelled is a re-run, never the pull request's own red, even when
a newer run of the workflow passed that need (validate_run_rollup's RUN_JOBS).

cmux#75013 at 0e54fbaf, 2026-12-09: CI run 48195676614's 'CI fast guards' hit its 10-minute limit and was cancelled,
and ci-status failed on `fast-guards: cancelled`; no job under ci-status's needs failed. A newer CI run at the same head
(48196535687) passed the fast guards, so head_jobs passed over the cancelled job (superseding_check), validate_run_rollup
saw no child at all and refused "'ci-status': no failed job under its needs (...)", and the land queue stopped the PR
own_red. The fixture is that run's own job list (the jobs API, slimmed to the fields read) and the ci-status job's
failed step lines."""
import json
import sys
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

FIXTURES = Path(__file__).resolve().parent / "fixtures"
RUN_TEXT = (FIXTURES / "ci_status_cancelled_need_75013.json").read_text()
RUN = json.loads(RUN_TEXT)
LOG = (FIXTURES / "ci_status_cancelled_need_75013.log").read_text()
REPO = "manaflow-ai/cmux"
SHA = RUN["head_sha"]
NEWER_RUN = 48196535687


class FakeGitHub:
    def log(self, repo, job):
        assert job["name"] == "ci-status", job["name"]
        return LOG


def newer_green(repo, sha, job, github, seen):
    """superseding_check as it answered at 0e54fbaf: the newer CI run passed 'CI fast guards'."""
    if job["name"] == "CI fast guards":
        return {"name": job["name"], "status": "completed", "conclusion": "success", "job_id": job["id"] + 1,
                "run_id": NEWER_RUN}
    return None


class CancelledNeedIsARerun(unittest.TestCase):
    def jobs(self):
        """Fresh copies of the run's REST API job records (not workflow jobs), parsed again from the fixture."""
        return json.loads(RUN_TEXT)["jobs"]

    def test_the_fixture_is_the_75013_shape(self):
        reds = {job["name"]: job["conclusion"] for job in RUN["jobs"]
                if job["conclusion"] not in ("success", "skipped")}
        self.assertEqual(reds, {"CI fast guards": "cancelled", "ci-status": "failure"})

    def head_jobs(self, check=newer_green):
        with unittest.mock.patch.object(bre, "last_real_jobs", lambda repo, run, github: self.jobs()), \
                unittest.mock.patch.object(bre, "superseding_run", lambda *a, **k: None), \
                unittest.mock.patch.object(bre, "superseding_check", check), \
                unittest.mock.patch.object(bre, "superseding_fresh_run", lambda *a, **k: None):
            return bre.head_jobs(REPO, SHA, [RUN["run"]], [], FakeGitHub(), ignored=[], seen={})

    def test_a_cancelled_need_a_newer_run_passed_is_named_as_a_rerun(self):
        with self.assertRaises(bre.Refused) as refused:
            self.head_jobs()
        said = str(refused.exception)
        self.assertIn("CI fast guards (cancelled)", said)
        self.assertIn("holds no verdict", said)
        self.assertIn(f"run-requeue {REPO} {RUN['run']}", said)
        self.assertNotIn("no failed job under its needs (", said)

    def test_a_cancelled_need_with_no_newer_run_is_named_as_before(self):
        with self.assertRaises(bre.Refused) as refused:
            self.head_jobs(check=lambda *a, **k: None)
        self.assertIn("CI fast guards (cancelled)", str(refused.exception))

    def test_a_failed_need_beside_the_cancelled_one_is_still_compared(self):
        jobs = self.jobs()
        failed = next(job for job in jobs if job["name"] == "Fast static checks")
        failed["conclusion"] = "failure"
        self.assertIsNone(bre.validate_run_rollup("ci-status", [failed], REPO,
                                                  next(j for j in jobs if j["name"] == "ci-status"),
                                                  None, run_jobs=jobs))

    def test_with_no_run_jobs_the_old_words_stand(self):
        # A caller that hands no job list keeps the plain refusal: nothing here invents a cancelled need.
        rollup = next(job for job in self.jobs() if job["name"] == "ci-status")
        with self.assertRaisesRegex(bre.Refused, r"no failed job under its needs \("):
            bre.validate_run_rollup("ci-status", [], REPO, rollup, None)


if __name__ == "__main__":
    unittest.main()
