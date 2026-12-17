#!/usr/bin/env python3
"""Rules of scripts/ci/pr_labels.py: python3 scripts/ci/pr_labels_test.py"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pr_labels as pl  # noqa: E402

FOOTER = ("Agent session: [lane](https://cmux.com/deeplink/agent?harness=claude&session=01a&model=claude-opus-5-5)\n"
          "Generated with [Claude Code](https://claude.com/claude-code)")


def pr(**kw):
    base = {"number": 1, "title": "", "body": "", "author": "some-bot[bot]", "author_type": "Bot",
            "labels": [], "base": "feat-cmux-next", "files": []}
    base.update(kw)
    return base


class Rules(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cfg = pl.load_config()

    def test_agent_pr_gets_area_kind_harness_model(self):
        add = pl.plan_pr(self.cfg, pr(title="ci: fix the router", body=FOOTER, files=[".github/workflows/a.yml"]))
        self.assertEqual(add, {"area: build-and-ci", "kind:bug", "harness:claude", "model:claude-opus-5-5"})

    def test_existing_labels_are_kept(self):
        add = pl.plan_pr(self.cfg, pr(title="feat: x", body=FOOTER, files=["docs/a.md"],
                                      labels=["area: ios", "kind:chore", "harness:codex", "model:gpt-6"]))
        self.assertEqual(add, set())

    def test_a_persons_pr_is_never_touched(self):
        self.assertIsNone(pl.plan_pr(self.cfg, pr(author="someone", author_type="User", body=FOOTER)))

    def test_a_listed_agent_account_pr_is_labeled_like_a_bots(self):
        got = pl.plan_pr(self.cfg, pr(author="TeamLeaderLeo", author_type="User", body=FOOTER))
        self.assertEqual(got, pl.plan_pr(self.cfg, pr(body=FOOTER)))
        self.assertTrue(got)

    def test_other_base_is_not_touched(self):
        self.assertIsNone(pl.plan_pr(self.cfg, pr(base="main", body=FOOTER)))
        self.assertIsNone(pl.plan_pr(self.cfg, pr(base=None, body=FOOTER)))

    def test_model_from_co_authored_by(self):
        self.assertEqual(pl.models(self.cfg, "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"),
                         ["claude-opus-5-5"])

    def test_docs_only_kind(self):
        self.assertEqual(pl.pr_kind(self.cfg, "Update notes", ["docs/a.md", "README.md"]), "docs")

    def test_glob(self):
        self.assertTrue(pl.glob_re("**/*.md").match("README.md"))
        self.assertTrue(pl.glob_re("**/*.md").match("docs/a/b.md"))
        self.assertFalse(pl.glob_re("docs/*").match("docs/a/b.md"))


class Fetch(unittest.TestCase):
    """A GraphQL page that times out (gh: "unexpected end of JSON input") is asked again smaller, not a red run."""

    def run_with(self, fake):
        import json
        import types
        calls, run, sleep = [], pl.subprocess.run, pl.time.sleep

        def fake_run(cmd, **_):
            n = int(next(a for a in cmd if a.startswith("n="))[2:])
            calls.append(n)
            return fake(n, json, types)
        pl.subprocess.run, pl.time.sleep = fake_run, lambda _s: None
        try:
            return calls, pl.fetch_prs("o", "r")
        finally:
            pl.subprocess.run, pl.time.sleep = run, sleep

    def test_empty_body_halves_the_page(self):
        node = {"number": 7, "title": "", "body": "", "baseRefName": "feat-cmux-next",
                "author": {"login": "a", "__typename": "Bot"}, "labels": {"nodes": []}, "files": {"nodes": []}}

        def fake(n, json, types):
            if n > 12:
                return types.SimpleNamespace(returncode=1, stdout="", stderr="unexpected end of JSON input")
            page = {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": [node]}
            return types.SimpleNamespace(returncode=0, stderr="", stdout=json.dumps({"data": {"repository": {"pullRequests": page}}}))
        calls, prs = self.run_with(fake)
        self.assertEqual(calls, [50, 50, 25, 25, 12])
        self.assertEqual([p["number"] for p in prs], [7])

    def test_other_errors_still_raise(self):
        with self.assertRaises(RuntimeError):
            self.run_with(lambda n, json, types: types.SimpleNamespace(returncode=1, stdout="", stderr="HTTP 401: Bad credentials"))


class SpentHour(unittest.TestCase):
    """Run 49594676326 (main, 2026-12-15): the floor step saw 1577 core calls left, the ~10 min open-PR read ran
    on GraphQL, and by then the shared GITHUB_TOKEN hour was below the shim's reserve, so REST GET /labels was
    refused and the pass went red. A dry run sends nothing on the core hour; a pass the hour refuses stops for
    the next tick, as under the floor step."""

    HOLD = ("gh: API rate limit exceeded: this token's hour has 136 core calls left, held for NIGHTLY attest and "
            "publish until 1797354350 (scripts/ci/api_call_log/gh, API_CALL_LOG_RESERVE_FLOOR=200)")
    NODE = {"number": 7, "title": "ci: x", "body": FOOTER, "baseRefName": "feat-cmux-next",
            "author": {"login": "a[bot]", "__typename": "Bot"}, "labels": {"nodes": []},
            "files": {"nodes": [{"path": ".github/workflows/a.yml"}]}}

    def run_pass(self, dry):
        import json
        import types
        core, run, sleep = [], pl.subprocess.run, pl.time.sleep

        def fake_run(cmd, **_):
            if cmd[1:3] != ["api", "graphql"]:
                core.append(" ".join(cmd[1:4]))
                return types.SimpleNamespace(returncode=1, stdout="", stderr=self.HOLD)
            q = next(a for a in cmd if a.startswith("query="))
            page = {"pageInfo": {"hasNextPage": False, "endCursor": None}}
            if "pullRequests" in q:
                d = {"pullRequests": dict(page, nodes=[self.NODE])}
            else:
                d = {"labels": dict(page, nodes=[{"name": "kind:bug"}, {"name": "harness:claude"}])}
            return types.SimpleNamespace(returncode=0, stderr="", stdout=json.dumps({"data": {"repository": d}}))
        pl.subprocess.run, pl.time.sleep = fake_run, lambda _s: None
        argv = ["run", "--repo", "o/r", "--max-writes", "300"] + (["--dry-run"] if dry else [])
        try:
            try:
                rc = pl.main(argv)
            except RuntimeError as e:
                rc = f"raised: {e}"
            return core, rc
        finally:
            pl.subprocess.run, pl.time.sleep = run, sleep

    def test_dry_run_sends_nothing_on_the_core_hour(self):
        core, rc = self.run_pass(dry=True)
        self.assertEqual(core, [])
        self.assertEqual(rc, 0)

    def test_a_refused_write_ends_the_pass_for_the_next_tick(self):
        core, rc = self.run_pass(dry=False)
        self.assertEqual(len(core), 1)  # the first refused call stops the pass; nothing is retried into the hold
        self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
