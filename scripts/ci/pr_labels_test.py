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


if __name__ == "__main__":
    unittest.main()
