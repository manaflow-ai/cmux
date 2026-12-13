"""cmux#82598 (2026-12-13): a `cmux-next/warm-compile` error saying "no verdict (the warm lane could not build ...)"
is no compile verdict, so it is ignored, never refused red_not_excused for want of a base commit with the status.
A failure (a real compile verdict) is still judged, never ignored."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

REPO = "manaflow-ai/cmux"
SHA = "2" * 40


class FakeGitHub:
    def __init__(self, status):
        self.status, self.routes = status, []

    def json(self, route):
        self.routes.append(route)
        if route.startswith(f"repos/{REPO}/commits/{SHA}/status"):
            return {"statuses": [self.status]}
        if "/actions/runs?" in route:
            return {"workflow_runs": []}
        if "/commits?" in route or route.endswith("/status"):
            return [] if "/commits?" in route else {"statuses": []}
        raise bre.Refused(f"unexpected route {route}")


def status(state, description):
    return {"context": bre.WARM_COMPILE_STATUS, "state": state, "description": description, "target_url": ""}


class WarmCompileNoVerdict(unittest.TestCase):
    def test_a_no_verdict_error_is_ignored_without_reading_runs(self):
        gh = FakeGitHub(status("error", "no verdict (the warm lane could not build; not a compile error)"))
        line = bre.status_job(REPO, SHA, bre.WARM_COMPILE_STATUS, gh, base="main")
        self.assertIsInstance(line, str)
        self.assertTrue(line.startswith(f"ignored '{bre.WARM_COMPILE_STATUS}'"), line)
        self.assertEqual(len(gh.routes), 1)  # the status alone decides

    def test_a_failure_is_a_verdict_and_is_never_ignored(self):
        gh = FakeGitHub(status("failure", "compile failed: 3 errors"))
        try:
            line = bre.status_job(REPO, SHA, bre.WARM_COMPILE_STATUS, gh, base="main")
        except bre.Refused:
            return
        self.assertFalse(str(line).startswith("ignored"), line)

    def test_another_error_is_not_ignored(self):
        gh = FakeGitHub(status("error", "compile errored"))
        try:
            line = bre.status_job(REPO, SHA, bre.WARM_COMPILE_STATUS, gh, base="main")
        except bre.Refused:
            return
        self.assertFalse(str(line).startswith("ignored"), line)


if __name__ == "__main__":
    unittest.main()
