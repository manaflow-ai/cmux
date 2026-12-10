#!/usr/bin/env python3
"""scripts/ci/sparse_sibling_import_lint.py fails a sparse checkout that omits a sibling its script imports."""
from contextlib import redirect_stdout
import io
from pathlib import Path
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import sparse_sibling_import_lint as lint  # noqa: E402


def workflow(patterns: str) -> str:
    return ("name: t\non: workflow_dispatch\njobs:\n  tick:\n    runs-on: ubuntu-24.04\n    steps:\n"
            "      - uses: actions/checkout@v6\n        with:\n          ref: refs/heads/feat-cmux-next\n"
            "          sparse-checkout: |\n" + textwrap.indent(patterns.strip() + "\n", "            ")
            + "          sparse-checkout-cone-mode: false\n      - run: python3 scripts/ci/tick.py\n")


# The shape of post_merge_batch.py on 2026-12-03: a guarded sibling, then one imported only on a failure.
TICK = """
import os, sys
try:
    import job_deadline
except ImportError:
    job_deadline = None


def call():
    from github_refusal import gh_reason
    return gh_reason("")
"""


class LintTests(unittest.TestCase):
    def check(self, patterns: str, scripts: dict[str, str]) -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".github/workflows").mkdir(parents=True)
            (root / ".github/workflows/tick.yml").write_text(workflow(patterns), encoding="utf-8")
            (root / "scripts/ci").mkdir(parents=True)
            for name, text in scripts.items():
                (root / "scripts/ci" / name).write_text(textwrap.dedent(text), encoding="utf-8")
            out = io.StringIO()
            with redirect_stdout(out):
                code = lint.main(["--workflows", str(root / ".github/workflows"), "--root", str(root)])
            return code, out.getvalue()

    SCRIPTS = {"tick.py": TICK, "github_refusal.py": "def gh_reason(t):\n    return t\n", "job_deadline.py": ""}

    def test_one_file_checkout_of_a_script_with_a_failure_path_sibling_fails(self):
        # The 2026-12-01..03 red: ModuleNotFoundError: No module named 'github_refusal'.
        code, out = self.check("scripts/ci/tick.py\n.github/post-merge-batch.json", self.SCRIPTS)
        self.assertEqual(code, 1)
        self.assertIn("tick.yml:10: sparse checkout lists scripts/ci/tick.py, which imports github_refusal", out)
        self.assertNotIn("job_deadline", out)  # its ImportError fallback covers a missing file

    def test_listing_the_sibling_passes(self):
        code, out = self.check("scripts/ci/tick.py\nscripts/ci/github_refusal.py", self.SCRIPTS)
        self.assertEqual((code, out), (0, ""))

    def test_a_directory_glob_or_directory_covers_every_sibling(self):
        for patterns in ("/scripts/ci/*.py", "scripts/ci/", "/scripts/ci/tick.py\n/scripts/ci/*.py"):
            with self.subTest(patterns=patterns):
                self.assertEqual(self.check(patterns, self.SCRIPTS), (0, ""))

    def test_a_negated_pattern_uncovers_a_sibling(self):
        code, out = self.check("/scripts/ci/*.py\n!/scripts/ci/github_refusal.py", self.SCRIPTS)
        self.assertEqual(code, 1)
        self.assertIn("which imports github_refusal", out)

    def test_a_script_listed_by_a_glob_is_followed(self):
        code, out = self.check("scripts/ci/ti*.py", self.SCRIPTS)
        self.assertEqual(code, 1)
        self.assertIn("lists scripts/ci/tick.py, which imports github_refusal", out)

    def test_a_root_anchored_glob_covers_only_the_root(self):
        # Git reads `/*.py` as root-level files only, not scripts/ci's.
        code, out = self.check("/scripts/ci/tick.py\n/*.py", self.SCRIPTS)
        self.assertEqual(code, 1)
        self.assertIn("which imports github_refusal", out)

    def test_a_double_star_matches_zero_directories(self):
        # `/scripts/**/ci/tick.py` checks out scripts/ci/tick.py, so its imports are followed.
        code, out = self.check("/scripts/**/ci/tick.py", self.SCRIPTS)
        self.assertEqual(code, 1)
        self.assertIn("lists scripts/ci/tick.py, which imports github_refusal", out)

    def test_backslash_escapes_match_as_git_does(self):
        self.assertTrue(lint.covered("scripts/ci/!x.py", ["/scripts/ci/\\!x.py"]))
        self.assertTrue(lint.covered("scripts/ci/a b.py", ["/scripts/ci/a\\ b.py"]))
        self.assertTrue(lint.covered("scripts/ci/*.py", ["/scripts/ci/\\*.py"]))
        self.assertFalse(lint.covered("scripts/ci/tick.py", ["/scripts/ci/\\*.py"]))

    def test_a_sibling_of_a_sibling_counts(self):
        scripts = {"tick.py": "import a\n", "a.py": "import b\n", "b.py": ""}
        code, out = self.check("scripts/ci/tick.py\nscripts/ci/a.py", scripts)
        self.assertEqual(code, 1)
        self.assertIn("lists scripts/ci/a.py, which imports b", out)

    def test_a_script_absent_from_this_checkout_is_skipped(self):
        self.assertEqual(self.check("scripts/ci/elsewhere.py", self.SCRIPTS), (0, ""))

    def test_nightly_smoke_tooling_checkout_carries_the_app_copy_helper(self):
        # Main checks out the smoke script from feat-cmux-next, so the generic
        # lint cannot infer this import from main's own source tree.
        workflow = ROOT / ".github/workflows/nightly-next-launch-smoke.yml"
        text = workflow.read_text(encoding="utf-8").replace("sparse: |", "sparse-checkout: |")
        smoke = "scripts/ci/fresh_home_launch_smoke.py"
        checkouts = [
            (line, patterns) for line, patterns in lint.sparse_lists(text)
            if smoke in patterns
        ]
        self.assertEqual(len(checkouts), 2, "expected the mirror and GitHub smoke checkouts")
        for line, patterns in checkouts:
            with self.subTest(line=line):
                self.assertTrue(lint.covered("scripts/ci/apfs_clone.py", patterns),
                                "the smoke app copy imports apfs_clone without the overlay")

    def test_the_repository_workflows_pass(self):
        out = io.StringIO()
        with redirect_stdout(out):
            code = lint.main([])
        self.assertEqual(code, 0, out.getvalue())


if __name__ == "__main__":
    unittest.main()
