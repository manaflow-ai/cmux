"""base_red_excuse shares a completed run's jobs and a commit's final statuses with every judge on the host
(2026-12-10, forge-gh-calls-per-pr-90). On one land host 1,331 of 2,093 run job-list reads in 2 h were of a run another
judge had read, and 1,100 of 1,217 combined commit statuses. A run any judge read live, completed, counts as known for
RUN_SEEN_SECONDS, so its kept job list serves the next judge; a queued, running or re-run run reads live. A commit's
statuses, every one final, serve the next judge for STATUS_KEEP_SECONDS (none at all, STATUS_NONE_KEEP_SECONDS);
pending, an old entry and
BASE_RED_EXCUSE_SHARED_READS=off read live. Every lookup is counted on the host's gh-quota log."""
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

REPO = "manaflow-ai/cmux"
RUN_ID = 7001
RUN = f"repos/{REPO}/actions/runs/{RUN_ID}"
JOBS = f"{RUN}/jobs?filter=latest&per_page=100"
SHA = "d" * 40
LIST = f"repos/{REPO}/actions/runs?head_sha={'c' * 40}&per_page=100"
STATUS = f"repos/{REPO}/commits/{SHA}/status?per_page=100"


def run(status: str = "completed", attempt: int = 1) -> dict:
    return {"id": RUN_ID, "workflow_id": 9, "event": "pull_request", "status": status,
            "conclusion": "failure" if status == "completed" else None, "run_attempt": attempt,
            "updated_at": f"2026-12-10T12:0{attempt}:00Z", "head_sha": "c" * 40}


def jobs(status: str = "completed", attempt: int = 1) -> dict:
    return {"total_count": 1, "jobs": [{"id": 1, "run_id": RUN_ID, "name": "tests", "status": status,
                                        "conclusion": "failure" if status == "completed" else None,
                                        "run_attempt": attempt}]}


def statuses(*states: str) -> dict:
    return {"state": "success", "total_count": len(states),
            "statuses": [{"context": f"c{n}", "state": state} for n, state in enumerate(states)]}


class Live(bre.GitHub):
    """bre.GitHub with its network read replaced: answers ANSWERS[route] and counts each live read."""

    def __init__(self, answers: dict):
        self.answers, self.reads = answers, []

    def live_json(self, route, *, paginate=False, per_page=100):
        self.reads.append(route)
        found = json.loads(json.dumps(self.answers[route]))
        return [found] if paginate else found


class SharedReads(unittest.TestCase):

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.state = Path(folder.name) / "gh-quota"
        self.state.mkdir()
        (self.state / "calls.jsonl").write_text("")
        env = unittest.mock.patch.dict(os.environ, {bre.JOBS_CACHE_ENV: str(Path(folder.name) / "jobs"),
                                                    "GH_QUOTA_STATE": str(self.state),
                                                    "GH_QUOTA_CALLER": "session:test"})
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop(bre.SHARED_READS_ENV, None)
        glaeda = unittest.mock.patch.object(bre, "glaeda_log", None)
        glaeda.start()
        self.addCleanup(glaeda.stop)
        bre.KEPT_COUNTS.clear()

    def judge(self, answers: dict, *routes: str, paginate: bool = False) -> Live:
        """One judge (its own judgement memo, as a new process has) reading ROUTES in order."""
        github = Live(answers)
        token = bre.JUDGEMENT_READS.set({})
        try:
            for route in routes:
                github.json(route, paginate=paginate)
        finally:
            bre.JUDGEMENT_READS.reset(token)
        return github

    def age_seen(self, seconds: float) -> None:
        path = bre.settled_file(RUN)
        then = time.time() - seconds
        os.utime(path, (then, then))

    # Jobs.
    def test_a_completed_runs_jobs_serve_a_judge_that_never_read_the_run(self):
        self.judge({RUN: run(), JOBS: jobs()}, RUN, JOBS)
        second = self.judge({JOBS: jobs()}, JOBS)
        self.assertEqual(second.reads, [])
        self.assertEqual(bre.KEPT_COUNTS[("run-jobs", "hit")], 1)
        calls = [json.loads(line) for line in (self.state / "calls.jsonl").read_text().splitlines()]
        self.assertEqual([(c["via"], c["kept"], c["call"]) for c in calls], [("kept", "run-jobs", f"api {RUN}/jobs")])

    def test_a_judge_that_reads_the_jobs_first_keeps_them_for_the_next(self):
        self.judge({RUN: run()}, RUN)  # another judge saw the run completed
        self.judge({JOBS: jobs()}, JOBS)
        third = self.judge({JOBS: jobs()}, JOBS)
        self.assertEqual(third.reads, [])

    def test_a_run_seen_long_ago_is_read_live(self):
        self.judge({RUN: run(), JOBS: jobs()}, RUN, JOBS)
        self.age_seen(bre.RUN_SEEN_SECONDS + 5)
        second = self.judge({JOBS: jobs()}, JOBS)
        self.assertEqual(second.reads, [JOBS])
        self.assertEqual(bre.KEPT_COUNTS[("run-jobs", "miss")], 2)

    def test_a_running_runs_jobs_are_never_kept(self):
        self.judge({RUN: run("in_progress"), JOBS: jobs("in_progress")}, RUN, JOBS)
        second = self.judge({JOBS: jobs("in_progress")}, JOBS)
        self.assertEqual(second.reads, [JOBS])

    def test_a_run_seen_rerunning_is_read_live_at_once(self):
        self.judge({RUN: run(), JOBS: jobs()}, RUN, JOBS)
        self.judge({LIST: {"workflow_runs": [run("queued", attempt=2)]}}, LIST)  # a re-run started, seen in a list
        second = self.judge({JOBS: jobs("queued", attempt=2)}, JOBS)
        self.assertEqual(second.reads, [JOBS])

    def test_a_run_read_by_id_within_the_bound_is_served_its_seen_record(self):
        # The bound cmux-gh's run state has too: a re-run is seen by the next live list, or after RUN_SEEN_SECONDS.
        self.judge({RUN: run()}, RUN)
        self.assertEqual(self.judge({RUN: run("queued", attempt=2)}, RUN).reads, [])
        self.age_seen(bre.RUN_SEEN_SECONDS + 5)
        self.assertEqual(self.judge({RUN: run("queued", attempt=2)}, RUN).reads, [RUN])

    def test_a_served_base_window_does_not_renew_the_seen_time(self):
        self.judge({RUN: run()}, RUN)
        self.age_seen(bre.RUN_SEEN_SECONDS - 60)
        before = bre.settled_file(RUN).stat().st_mtime
        token = bre.JUDGEMENT_READS.set({})
        try:
            bre.note_live_runs(REPO, {"workflow_runs": [run()]}, seen_live=False)
        finally:
            bre.JUDGEMENT_READS.reset(token)
        self.assertEqual(bre.settled_file(RUN).stat().st_mtime, before)

    def test_off_reads_jobs_live(self):
        self.judge({RUN: run(), JOBS: jobs()}, RUN, JOBS)
        os.environ[bre.SHARED_READS_ENV] = "off"
        second = self.judge({JOBS: jobs()}, JOBS)
        self.assertEqual(second.reads, [JOBS])

    # Statuses.
    def test_final_statuses_serve_the_next_judge(self):
        self.judge({STATUS: statuses("success", "failure")}, STATUS)
        second = self.judge({STATUS: statuses("success", "failure")}, STATUS)
        self.assertEqual(second.reads, [])
        self.assertEqual(bre.KEPT_COUNTS[("commit-status", "hit")], 1)
        self.assertEqual(bre.KEPT_COUNTS[("commit-status", "miss")], 1)
        kept = [json.loads(line) for line in (self.state / "kept.jsonl").read_text().splitlines()]
        self.assertEqual([(row["kind"], row["hit"]) for row in kept],
                         [("commit-status", False), ("commit-status", True)])

    def test_pages_of_final_statuses_serve_a_paginated_read(self):
        self.judge({STATUS: statuses("success")}, STATUS, paginate=True)
        second = Live({STATUS: statuses("success")})
        token = bre.JUDGEMENT_READS.set({})
        try:
            found = second.json(STATUS, paginate=True)
        finally:
            bre.JUDGEMENT_READS.reset(token)
        self.assertEqual(second.reads, [])
        self.assertIsInstance(found, list)

    def test_a_pending_status_is_never_kept(self):
        self.judge({STATUS: statuses("success", "pending")}, STATUS)
        self.assertEqual(self.judge({STATUS: statuses("success")}, STATUS).reads, [STATUS])

    def test_a_commit_with_no_status_is_kept_briefly(self):
        self.judge({STATUS: statuses()}, STATUS)
        self.assertEqual(self.judge({STATUS: statuses()}, STATUS).reads, [])
        with unittest.mock.patch.object(bre.time, "time",
                                        return_value=time.time() + bre.STATUS_NONE_KEEP_SECONDS + 5):
            self.assertEqual(self.judge({STATUS: statuses()}, STATUS).reads, [STATUS])

    def test_old_statuses_are_read_live(self):
        self.judge({STATUS: statuses("success")}, STATUS)
        with unittest.mock.patch.object(bre.time, "time", return_value=time.time() + bre.STATUS_KEEP_SECONDS + 5):
            self.assertEqual(self.judge({STATUS: statuses("success")}, STATUS).reads, [STATUS])

    def test_off_reads_statuses_live(self):
        self.judge({STATUS: statuses("success")}, STATUS)
        os.environ[bre.SHARED_READS_ENV] = "off"
        self.assertEqual(self.judge({STATUS: statuses("success")}, STATUS).reads, [STATUS])

    def test_other_commit_reads_are_not_statuses(self):
        self.assertIsNone(bre.COMMIT_STATUS.fullmatch(f"repos/{REPO}/commits/{SHA}/statuses?per_page=100&page=1"))
        self.assertIsNone(bre.COMMIT_STATUS.fullmatch(f"repos/{REPO}/commits/main/status?per_page=100"))

    def test_http_pool_used_for_controller_and_range_reads_with_monkeypatch_fallback(self):
        payload = json.dumps({
            "status_complete": True,
            "sha": SHA,
            "repo": REPO,
            "status": {"sha": SHA, "state": "success", "total_count": 0, "statuses": []},
        }).encode()
        pool = unittest.mock.MagicMock()
        pool.request.return_value = (200, payload, {})
        with unittest.mock.patch.dict(os.environ, {bre.STATUS_CONTROLLER_ENV: "http://127.0.0.1:9999"}), \
                unittest.mock.patch.object(bre, "_receipt_http_pool", return_value=pool):
            got = bre.controller_status(REPO, SHA)
        self.assertEqual(got, {"sha": SHA, "state": "success", "total_count": 0, "statuses": []})
        self.assertEqual(pool.request.call_count, 1)

        patched = unittest.mock.MagicMock(return_value=(200, payload, {}))
        with unittest.mock.patch.dict(os.environ, {bre.STATUS_CONTROLLER_ENV: "http://127.0.0.1:9999"}), \
                unittest.mock.patch.object(bre.deadline_http, "request", patched):
            got2 = bre.controller_status(REPO, SHA)
        self.assertEqual(got2, {"sha": SHA, "state": "success", "total_count": 0, "statuses": []})
        self.assertEqual(patched.call_count, 1)


if __name__ == "__main__":
    unittest.main()
