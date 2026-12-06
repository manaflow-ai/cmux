"""scripts/ci/tree_result.py: a restored record counts only as a green result of the same job for the same input
tree, and says which run earned it."""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("tree_result", ROOT / "scripts/ci/tree_result.py")
tree_result = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tree_result)

ENV = {"GITHUB_SHA": "a" * 40, "GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/feat-cmux-next",
       "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": "77", "GITHUB_RUN_ATTEMPT": "2"}


class TreeResult(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name) / ".tree-result"

    def test_a_marked_result_is_said_with_its_run(self):
        tree_result.mark(self.dir, "acpmux-tests", "k" * 64, ENV)
        ok, line = tree_result.said(self.dir, "acpmux-tests", "k" * 64)
        self.assertTrue(ok)
        self.assertIn("https://github.com/manaflow-ai/cmux/actions/runs/77/attempts/2", line)
        self.assertIn("aaaaaaaaaaaa", line)

    def test_another_jobs_or_another_keys_record_is_no_hit(self):
        tree_result.mark(self.dir, "acpmux-tests", "k" * 64, ENV)
        self.assertFalse(tree_result.said(self.dir, "acpmux-sim", "k" * 64)[0])
        self.assertFalse(tree_result.said(self.dir, "acpmux-tests", "j" * 64)[0])

    def test_a_record_that_is_not_green_or_not_readable_is_no_hit(self):
        self.assertFalse(tree_result.said(self.dir, "acpmux-tests", "k")[0])  # nothing restored
        self.dir.mkdir()
        (self.dir / tree_result.RECORD).write_text("{", encoding="utf-8")
        self.assertFalse(tree_result.said(self.dir, "acpmux-tests", "k")[0])
        (self.dir / tree_result.RECORD).write_text(json.dumps(
            {"job": "acpmux-tests", "key": "k", "conclusion": "failure"}), encoding="utf-8")
        self.assertFalse(tree_result.said(self.dir, "acpmux-tests", "k")[0])

    def test_a_push_takes_no_pull_request_record(self):
        tree_result.mark(self.dir, "api-workerd-1", "k" * 64, {**ENV, "GITHUB_EVENT_NAME": "pull_request"})
        self.assertFalse(tree_result.said(self.dir, "api-workerd-1", "k" * 64, "push")[0])
        self.assertTrue(tree_result.said(self.dir, "api-workerd-1", "k" * 64, "pull_request")[0])
        tree_result.mark(self.dir, "api-workerd-1", "k" * 64, ENV)  # a push record serves both
        self.assertTrue(tree_result.said(self.dir, "api-workerd-1", "k" * 64, "push")[0])
        self.assertTrue(tree_result.said(self.dir, "api-workerd-1", "k" * 64, "pull_request")[0])

    def test_the_cli_exits_1_on_a_miss(self):
        self.assertEqual(tree_result.main(["said", "--dir", str(self.dir), "--job", "x", "--key", "k"]), 1)


class Seen(unittest.TestCase):
    def test_every_job_needs_its_exact_record_under_a_ref_read(self):
        entries = {"refs/heads/feat-cmux-next": [{"key": "tree-result-api-workerd-1-aa", "created_at": "t1"}],
                   "refs/heads/main": [{"key": "tree-result-api-workerd-2-bb", "created_at": "t2"}]}
        found = tree_result.seen({"api-workerd-1": "aa", "api-workerd-2": "bb"}, entries)
        self.assertEqual(found["api-workerd-1"]["ref"], "refs/heads/feat-cmux-next")
        self.assertEqual(found["api-workerd-2"]["ref"], "refs/heads/main")
        self.assertIsNone(tree_result.seen({"api-workerd-1": "a"}, entries)["api-workerd-1"])  # a prefix is no hit
        self.assertIsNone(tree_result.seen({"api-workerd-3": "aa"}, entries)["api-workerd-3"])

    def test_an_empty_key_is_no_hit(self):
        self.assertEqual(tree_result.main(["seen", "--prefix", "tree-result-x-", "--ref", "r", "x-1="]), 1)


class TheAction(unittest.TestCase):
    """.github/actions/tree-result: a pull request reuses, a push only where the caller opts in, and only a passed
    job saves."""

    def test_a_pull_request_restores_and_a_push_only_when_asked(self):
        text = (ROOT / ".github/actions/tree-result/action.yml").read_text(encoding="utf-8")
        self.assertIn("github.event_name == 'pull_request' || (github.event_name == 'push' && inputs.reuse-on-push == 'true')", text)
        self.assertIn('default: "false"', text)
        self.assertIn("steps.said.outcome == 'success'", text)


if __name__ == "__main__":
    unittest.main()
