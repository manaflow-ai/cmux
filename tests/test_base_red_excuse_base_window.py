"""base_red_excuse keeps one base window per base tip for every judge on the host (2026-12-10,
forge-gh-calls-per-pr-90). Every judge of a red into a base is its own process and lists the same "runs of workflow W
on BASE" window; on one land host 1,577 of 1,598 such reads in 2 h were a window another judge had just read. A window
whose every run is completed is kept under the tip the judge's own compare names and served to the next judge at that
tip for BASE_WINDOW_KEEP_SECONDS; a window with a run still going, a moved tip, an unknown tip, an old entry and
BASE_RED_EXCUSE_BASE_WINDOW=off all read live. Hits and misses are counted on the host's gh-quota log."""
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
BASE = "main"
HEAD = "a" * 40
TIP = "b" * 40
WINDOW = f"repos/{REPO}/actions/workflows/ci.yml/runs?branch={BASE}&per_page={bre.BASE_RUNS_PAGE}"
COMPARE = f"repos/{REPO}/compare/{BASE}...{HEAD}?per_page=1"


def run(run_id: int, status: str = "completed") -> dict:
    return {"id": run_id, "workflow_id": 7, "event": "push", "status": status,
            "conclusion": "failure" if status == "completed" else None, "run_attempt": 1,
            "updated_at": "2026-12-10T12:00:00Z", "created_at": f"2026-12-10T12:00:{run_id % 60:02d}Z",
            "head_sha": "c" * 40, "path": ".github/workflows/ci.yml"}


class Live(bre.GitHub):
    """bre.GitHub with its network read replaced: answers ANSWERS[route] and counts each live read."""

    def __init__(self, answers: dict):
        self.answers, self.reads = answers, []

    def live_json(self, route, *, paginate=False, per_page=100):
        self.reads.append(route)
        return json.loads(json.dumps(self.answers[route]))


class BaseWindowShared(unittest.TestCase):

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.state = Path(folder.name) / "gh-quota"
        self.state.mkdir()
        (self.state / "calls.jsonl").write_text("")
        (self.state / "base-window.jsonl").write_text("")
        env = unittest.mock.patch.dict(os.environ, {bre.JOBS_CACHE_ENV: str(Path(folder.name) / "jobs"),
                                                    "GH_QUOTA_STATE": str(self.state),
                                                    "GH_QUOTA_CALLER": "session:test"})
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop(bre.BASE_WINDOW_ENV, None)
        bre.BASE_WINDOW_COUNTS.clear()
        self.tip = TIP
        self.window = {"total_count": 2, "workflow_runs": [run(2), run(1)]}

    def judge(self, prime: bool = True) -> Live:
        """One judge (its own judgement memo, as a new process has): the compare, then the base window."""
        github = Live({COMPARE: {"base_commit": {"sha": self.tip}, "merge_base_commit": {"sha": self.tip}},
                       WINDOW: self.window})
        token = bre.JUDGEMENT_READS.set({})
        try:
            evidence = bre.Evidence(REPO, BASE, github, {}, HEAD if prime else None)
            self.listed = evidence.runs("ci.yml")
        finally:
            bre.JUDGEMENT_READS.reset(token)
        return github

    def test_a_second_judge_at_the_same_tip_reads_no_window(self):
        first, second = self.judge(), self.judge()
        self.assertEqual(first.reads.count(WINDOW), 1)
        self.assertEqual(second.reads.count(WINDOW), 0)
        self.assertEqual([r["id"] for r in self.listed], [2, 1])
        self.assertEqual(bre.BASE_WINDOW_COUNTS, {"miss": 1, "hit": 1})

    def test_a_hit_is_counted_on_the_gh_quota_log(self):
        self.judge(), self.judge()
        calls = [json.loads(line) for line in (self.state / "calls.jsonl").read_text().splitlines()]
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["via"], "kept")
        self.assertEqual(calls[0]["kept"], "base-window")
        self.assertIs(calls[0]["charged"], False)
        self.assertEqual(calls[0]["call"], f"api repos/{REPO}/actions/workflows/ci.yml/runs")
        self.assertEqual(calls[0]["caller"], "session:test")
        rows = [json.loads(line) for line in (self.state / "base-window.jsonl").read_text().splitlines()]
        self.assertEqual([row["hit"] for row in rows], [False, True])
        self.assertEqual({row["tip"] for row in rows}, {TIP})

    def test_a_served_windows_runs_count_as_read_now(self):
        self.judge()
        github = Live({COMPARE: {"base_commit": {"sha": TIP}}, WINDOW: self.window})
        token = bre.JUDGEMENT_READS.set({})
        try:
            bre.Evidence(REPO, BASE, github, {}, HEAD).runs("ci.yml")
            self.assertEqual(bre.run_now(REPO, 2)["status"], "completed")
        finally:
            bre.JUDGEMENT_READS.reset(token)

    def test_a_window_with_a_run_still_going_is_never_kept(self):
        self.window = {"total_count": 2, "workflow_runs": [run(2, "in_progress"), run(1)]}
        first, second = self.judge(), self.judge()
        self.assertEqual(second.reads.count(WINDOW), 1)
        self.window = {"total_count": 2, "workflow_runs": [run(2, "queued"), run(1)]}
        self.assertEqual(self.judge().reads.count(WINDOW), 1)

    def test_a_moved_tip_reads_live(self):
        self.judge()
        self.tip = "d" * 40
        self.assertEqual(self.judge().reads.count(WINDOW), 1)

    def test_an_unknown_tip_reads_live_and_keeps_nothing(self):
        self.judge(prime=False)
        self.assertEqual(self.judge(prime=False).reads.count(WINDOW), 1)
        self.assertEqual(bre.BASE_WINDOW_COUNTS, {})

    def test_an_old_entry_reads_live(self):
        self.judge()
        later = time.time() + bre.BASE_WINDOW_KEEP_SECONDS + 1
        with unittest.mock.patch.object(bre.time, "time", lambda: later):
            self.assertEqual(self.judge().reads.count(WINDOW), 1)

    def test_off_reads_every_window_live(self):
        with unittest.mock.patch.dict(os.environ, {bre.BASE_WINDOW_ENV: "off"}):
            self.judge()
            self.assertEqual(self.judge().reads, [WINDOW])

    def test_a_reader_without_the_store_is_not_asked_for_a_compare(self):
        class Fake:
            def __init__(self):
                self.reads = []

            def json(self, route, **_):
                self.reads.append(route)
                return {"workflow_runs": []}
        fake = Fake()
        bre.Evidence(REPO, BASE, fake, {}, HEAD).runs("ci.yml")
        self.assertEqual(fake.reads, [WINDOW])

    def test_other_queries_of_a_workflow_are_not_windows(self):
        self.assertIsNone(bre.BASE_WINDOW_ROUTE.fullmatch(
            f"repos/{REPO}/actions/workflows/ci.yml/runs?branch={BASE}&event=workflow_dispatch&per_page=100"))
        self.assertIsNone(bre.BASE_WINDOW_ROUTE.fullmatch(
            f"repos/{REPO}/actions/workflows/ci.yml/runs?branch={BASE}&head_sha={TIP}&per_page=100"))
        self.assertIsNotNone(bre.BASE_WINDOW_ROUTE.fullmatch(WINDOW))


if __name__ == "__main__":
    unittest.main()
