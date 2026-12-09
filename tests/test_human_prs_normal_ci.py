"""Gates are for agents; people get normal CI (Leo, 2026-11-29). scripts/ci/pr_author.py, human_gate_detector.py."""
import os
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import human_gate_detector  # noqa: E402
import pr_author  # noqa: E402
import pr_router  # noqa: E402


def event(login, typ="User", ref="fix/thing"):
    repo = {"full_name": "manaflow-ai/cmux"}
    return {"action": "synchronize", "pull_request": {"draft": False, "user": {"login": login, "type": typ},
            "head": {"ref": ref, "repo": repo}, "base": {"ref": "feat-cmux-next", "repo": repo}, "labels": []}}


class AuthorTests(unittest.TestCase):
    def test_who_is_an_agent(self):
        self.assertTrue(pr_author.is_agent("cmux-agents-lander[bot]", "Bot"))
        self.assertTrue(pr_author.is_agent("app/cmux-agents-lander"))
        self.assertTrue(pr_author.is_agent("teamleaderleo"))
        self.assertTrue(pr_author.is_agent("austinywang", "User", "lane/x"))
        for person in ("austinywang", "azooz2003-bit", "lawrencecchen", "lucasr1b", "an-outside-contributor"):
            self.assertFalse(pr_author.is_agent(person, "User", "fix/x"), person)

    def test_no_pull_request_keeps_gates(self):
        self.assertTrue(pr_author.agent_pr({"ref": "refs/heads/feat-cmux-next"}))
        self.assertTrue(pr_author.agent_pr({"pull_request": {"head": {"ref": "fix/x"}}}))


class RouterStatusTests(unittest.TestCase):
    def setUp(self):
        os.environ.pop("CI_UI_PROOF", None)
        os.environ.pop("CI_LAND_TIER", None)

    def test_person_gets_success_statuses(self):
        e = event("austinywang")
        self.assertEqual(pr_router.land_status(e, ("cheap", "")), "success")
        self.assertEqual(pr_router.ui_status(e, ["Packages/macOS/CmuxNext/Sources/App/View.swift"])[0], "success")
        self.assertEqual(pr_router.ios_status(e, ["cmux-next-ios/App/A.swift"], [], "success")[0], "success")

    def test_agent_keeps_the_gates(self):
        e = event("cmux-agents-lander[bot]", "Bot", "lane/x")
        self.assertEqual(pr_router.land_status(e, ("cheap", "")), "pending")
        self.assertEqual(pr_router.ui_status(e, ["Packages/macOS/CmuxNext/Sources/App/View.swift"])[0], "pending")


class DetectorTests(unittest.TestCase):
    def test_every_gate_job_is_agent_only(self):
        self.assertEqual(human_gate_detector.static_findings(), [])

    def test_new_required_gate_is_flagged(self):
        rules = {"main": [{"type": "required_status_checks", "parameters": {"required_status_checks": [
            {"context": "CLA Assistant"}, {"context": "cmux/ui-proof"}]}}]}
        out = human_gate_detector.required_findings(rules)
        self.assertEqual(len(out), 1)
        self.assertIn("cmux/ui-proof", out[0])

    def test_web_status_is_normal_ci(self):
        # main requires `web / Web status` (the web build and test verdict); the live detector was red on it 2.1 d.
        rules = {"main": [{"type": "required_status_checks", "parameters": {"required_status_checks": [
            {"context": "CLA Assistant"}, {"context": "CLA policy guard"}, {"context": "backend migrations applied"},
            {"context": "web / Web status"}]}}]}
        self.assertEqual(human_gate_detector.required_findings(rules), [])

    def test_pending_agent_status_on_person_head_is_flagged(self):
        pr = {"number": 1, "user": {"login": "lawrencecchen", "type": "User"}, "head": {"ref": "fix/x"}}
        st = [{"context": "cmux/land-tier", "state": "pending"}, {"context": "CI / tests", "state": "pending"}]
        self.assertEqual(len(human_gate_detector.head_findings(pr, st)), 1)
        pr["user"] = {"login": "cmux-agents-lander[bot]", "type": "Bot"}
        self.assertEqual(human_gate_detector.head_findings(pr, st), [])

    def test_workflow_expression_matches_python(self):
        for word in ("'Bot'", "'[bot]'", "'teamleaderleo'", "'lane/'"):
            self.assertIn(word, pr_author.AGENT_PR_EXPR)


if __name__ == "__main__":
    unittest.main()
