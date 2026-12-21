#!/usr/bin/env python3
"""Unit tests for section-level ci/steps.toml diffing in ci_steps.py and scoping transition in pr_trigger_paths.py."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ci_steps  # noqa: E402
import pr_trigger_paths  # noqa: E402


class StepsTomlSectionDiffTest(unittest.TestCase):
    BASE_TOML = """
[jobs]
linux = "Linux"
ios = "iOS"
mac = "macOS"

[setup]
linux = "echo linux-setup"
ios = "echo ios-setup"
mac = "echo mac-setup"

[tools]
bun = "echo bun-1"
zig = "echo zig-1"

[step.webviews-typecheck]
job = "linux"
needs = ["bun"]
inputs = ["webviews/**"]
run = "bun run typecheck"

[step.other-linux]
job = "linux"
inputs = ["scripts/**"]
run = "echo other"

[step.ios-kit]
job = "ios"
inputs = ["cmux-next-ios/**"]
run = "echo ios-kit"

[step.mac-fast]
job = "mac"
needs = ["zig"]
inputs = ["Packages/macOS/CmuxNext/**"]
run = "echo mac-fast"
"""

    def _table(self, toml_text: str) -> ci_steps.Table:
        return ci_steps.parse(ci_steps.tomllib.loads(toml_text))

    def test_step_only_edit_routes_only_that_step_not_ios_or_mac(self) -> None:
        head = self.BASE_TOML.replace("bun run typecheck", "bun run typecheck --strict")
        diff = ci_steps.diff_steps_toml(self.BASE_TOML, head)
        self.assertFalse(diff.all_steps)
        self.assertEqual(diff.jobs, frozenset())
        self.assertEqual(diff.tools, frozenset())
        self.assertEqual(diff.steps, frozenset({"webviews-typecheck"}))

        tbl = self._table(head)
        self.assertEqual(
            ci_steps.route(tbl, ["ci/steps.toml"], steps_toml_diff=diff),
            {"linux": ["webviews-typecheck"]},
        )
        self.assertEqual(
            ci_steps.route(tbl, ["ci/steps.toml"], pr_scope=True, steps_toml_diff=diff),
            {"linux": ["webviews-typecheck"]},
        )

    def test_setup_change_routes_only_that_jobs_steps(self) -> None:
        head = self.BASE_TOML.replace("echo ios-setup", "echo ios-setup-v2")
        diff = ci_steps.diff_steps_toml(self.BASE_TOML, head)
        self.assertFalse(diff.all_steps)
        self.assertEqual(diff.jobs, frozenset({"ios"}))
        self.assertEqual(
            ci_steps.route(self._table(head), ["ci/steps.toml"], steps_toml_diff=diff),
            {"ios": ["ios-kit"]},
        )

    def test_tool_change_routes_only_steps_needing_that_tool(self) -> None:
        head = self.BASE_TOML.replace("echo bun-1", "echo bun-2")
        diff = ci_steps.diff_steps_toml(self.BASE_TOML, head)
        self.assertFalse(diff.all_steps)
        self.assertEqual(diff.tools, frozenset({"bun"}))
        self.assertEqual(
            ci_steps.route(self._table(head), ["ci/steps.toml"], steps_toml_diff=diff),
            {"linux": ["webviews-typecheck"]},
        )

    def test_jobs_or_parse_error_fails_open_to_all_steps(self) -> None:
        jobs_changed = self.BASE_TOML.replace('mac = "macOS"', 'mac = "macOS 26"')
        diff = ci_steps.diff_steps_toml(self.BASE_TOML, jobs_changed)
        self.assertTrue(diff.all_steps)
        self.assertEqual(
            ci_steps.route(self._table(jobs_changed), ["ci/steps.toml"], steps_toml_diff=diff),
            {"linux": ["webviews-typecheck", "other-linux"], "ios": ["ios-kit"], "mac": ["mac-fast"]},
        )
        self.assertTrue(ci_steps.diff_steps_toml(self.BASE_TOML, "[broken toml").all_steps)
        self.assertTrue(ci_steps.diff_steps_toml("[broken", self.BASE_TOML).all_steps)

    def test_comment_only_edit_routes_no_steps(self) -> None:
        head = "# comment\n" + self.BASE_TOML
        diff = ci_steps.diff_steps_toml(self.BASE_TOML, head)
        self.assertFalse(diff.all_steps)
        self.assertEqual(ci_steps.route(self._table(head), ["ci/steps.toml"], steps_toml_diff=diff), {})

    def test_git_merge_commit_narrows_and_non_merge_fails_open(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {
                "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@t",
                "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@t",
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "HOME": str(repo),
            }
            def git(*args: str) -> None:
                subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, env=env)

            git("init", "-b", "main")
            (repo / "ci").mkdir()
            (repo / "ci/steps.toml").write_text(self.BASE_TOML, encoding="utf-8")
            git("add", "ci/steps.toml")
            git("commit", "-qm", "base")

            git("checkout", "-qb", "pr")
            head_toml = self.BASE_TOML.replace("bun run typecheck", "bun run typecheck --strict")
            (repo / "ci/steps.toml").write_text(head_toml, encoding="utf-8")
            git("add", "ci/steps.toml")
            git("commit", "-qm", "edit webviews step")
            tbl = ci_steps.load(repo / "ci/steps.toml")
            self.assertEqual(set(ci_steps.route(tbl, ["ci/steps.toml"])), {"linux", "ios", "mac"})

            git("checkout", "-q", "main")
            (repo / "README.txt").write_text("base move\n", encoding="utf-8")
            git("add", "README.txt")
            git("commit", "-qm", "base move")
            git("merge", "--no-ff", "-qm", "merge pr", "pr")
            tbl_merge = ci_steps.load(repo / "ci/steps.toml")
            self.assertEqual(ci_steps.route(tbl_merge, ["ci/steps.toml"]), {"linux": ["webviews-typecheck"]})


class PrTriggerPathsScopingTest(unittest.TestCase):
    def test_scoping_allows_transition_both_unfiltered_and_filtered(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".github/workflows").mkdir(parents=True)
            (root / "scripts/ci").mkdir(parents=True)
            (root / pr_trigger_paths.MAP).write_text(
                json.dumps({
                    "derived": {},
                    "scoping": {".github/workflows/x.yml": "PR adds paths"},
                    "every_pr": {".github/workflows/x.yml": "a reason longer than twenty chars"},
                }),
                encoding="utf-8",
            )
            # Base (unfiltered) passes
            (root / ".github/workflows/x.yml").write_text(
                "on:\n  pull_request:\n    branches: [feat-cmux-next]\njobs: {}\n",
                encoding="utf-8",
            )
            self.assertEqual(pr_trigger_paths.detect(root), [])
            # PR (filtered) also passes while listed under scoping
            (root / ".github/workflows/x.yml").write_text(
                "on:\n  pull_request:\n    paths:\n      - \"ios/**\"\njobs: {}\n",
                encoding="utf-8",
            )
            self.assertEqual(pr_trigger_paths.detect(root), [])


if __name__ == "__main__":
    unittest.main()
