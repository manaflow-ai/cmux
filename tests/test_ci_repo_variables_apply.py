#!/usr/bin/env python3
"""Guards for the checked-in repository variables (.github/repo-variables.json) and their applier."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import apply_repo_variables as apply  # noqa: E402

FILE = ROOT / ".github" / "repo-variables.json"
WORKFLOW = ROOT / ".github" / "workflows" / "ci-repo-variables-apply.yml"


class RepoVariablesFileTest(unittest.TestCase):
    def test_every_key_is_allowlisted(self) -> None:
        names = json.loads(FILE.read_text())["variables"]
        self.assertEqual(sorted(set(names) - apply.ALLOWED), [])
        self.assertEqual(len(apply.load(FILE)), len(names))

    def test_no_xcode_26_6(self) -> None:
        self.assertNotIn("xcode-26.6", FILE.read_text())
        self.assertNotIn("Xcode_26.6", FILE.read_text())

    def test_unknown_or_secret_key_rejected(self) -> None:
        tmp = ROOT / "tests" / ".tmp-repo-variables.json"
        try:
            for name in ("CMUX_REPO_VARIABLES_TOKEN", "SOME_NEW_VARIABLE"):
                tmp.write_text(json.dumps({"variables": {name: "x"}}))
                with self.assertRaises(ValueError):
                    apply.load(tmp)
        finally:
            tmp.unlink(missing_ok=True)

    def test_desired_values_pass_the_check(self) -> None:
        desired = apply.load(FILE)
        env = {apply.check.RUNNER_VARIABLES_ENV: "MACOS_RUNNER_26=glaeda-std-xcode-27.2"}
        self.assertEqual(apply.check.problems(apply.merged_env(env, desired)), [])

    def test_changes_only_differences(self) -> None:
        env = {apply.check.RUNNER_VARIABLES_ENV: "MACOS_RUNNER_PR=glaeda-std-xcode-27.2\nMACOS_RUNNER_15=glaeda-std-xcode-26.6"}
        todo = apply.changes(env, {"MACOS_RUNNER_PR": "glaeda-std-xcode-27.2", "MACOS_RUNNER_15": "glaeda-std-xcode-27.2"})
        self.assertEqual(todo, {"MACOS_RUNNER_15": "glaeda-std-xcode-27.2"})


class ApplyWorkflowTest(unittest.TestCase):
    def test_main_only_no_pull_request(self) -> None:
        text = WORKFLOW.read_text()
        self.assertNotIn("pull_request", text)
        self.assertIn("github.ref == format('refs/heads/{0}', github.event.repository.default_branch)", text)
        self.assertIn("branches: [main]", text)

    def test_token_only_in_apply_step(self) -> None:
        text = WORKFLOW.read_text()
        self.assertEqual(text.count("secrets."), 1)
        validate, apply_step = text.split("- name: Set changed variables", 1)
        self.assertNotIn("GH_TOKEN", validate)
        self.assertIn("GH_TOKEN: ${{ secrets.CMUX_REPO_VARIABLES_TOKEN }}", apply_step)


if __name__ == "__main__":
    unittest.main()
