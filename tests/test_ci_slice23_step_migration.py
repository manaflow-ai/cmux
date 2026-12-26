#!/usr/bin/env python3
"""Tests for YAML-Exodus Slice 23 step-table migrations and host-ssh-fingerprints reuse guard."""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class Slice23StepMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci" / "steps.toml")
        cls.steps = cls.table.steps

    def test_fresh_chief_eval_unit_step(self) -> None:
        step = self.steps["fresh-chief-eval-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("Native/OptChat/optchat-chief/measure/chief_health.py", step.inputs)
        self.assertIn("Native/OptChat/optchat-chief/measure/replay_cases.py", step.inputs)
        self.assertIn("Native/OptChat/optchat-chief/measure/chief_digest.py", step.inputs)
        self.assertIn("python3 -m unittest test_chief_health test_replay_cases test_chief_digest", step.run)

    def test_cmux_next_tab_switch_unit_step(self) -> None:
        step = self.steps["cmux-next-tab-switch-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn(".github/workflows/cmux-next-tab-switch.yml", step.inputs)
        self.assertIn("scripts/cmux-next/tab_switch_gate.py", step.inputs)
        self.assertIn("scripts/ci/gh_expressions.py", step.inputs)
        self.assertIn("tests/test_cmux_next_tab_switch_gate.py", step.inputs)
        self.assertIn("python3 tests/test_cmux_next_tab_switch_gate.py", step.run)

    def test_ext_prompt_unit_step(self) -> None:
        step = self.steps["ext-prompt-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        # Both tests parse markdown files under skills/cmux-extension-author/, so **/*.md must NOT be ignored.
        self.assertNotIn("**/*.md", step.ignore)
        self.assertIn("scripts/cmux-next/ext-recipe-cold-model.py", step.inputs)
        self.assertIn("scripts/cmux-next/ext_prompt_composer.py", step.inputs)
        self.assertIn("scripts/cmux-next/ext_prompt_palette.py", step.inputs)
        self.assertIn("skills/cmux-extension-author/prompts/**", step.inputs)
        self.assertIn("skills/cmux-extension-author/recipes/composer-command.md", step.inputs)
        self.assertIn("examples/extensions/widget-clock/**", step.inputs)
        self.assertIn("python3 tests/test_ext_prompt_checks.py", step.run)
        self.assertIn("python3 tests/test_ext_prompt_composer.py", step.run)

    def test_web_bundles_report_env_unit_step(self) -> None:
        step = self.steps["web-bundles-report-env-unit"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertIs(step.land_gate, True)
        self.assertIs(step.pr_scope, False)
        self.assertIs(step.reads_diff, False)
        self.assertEqual(step.needs, ())
        self.assertIn("**/*.md", step.ignore)
        self.assertIn("scripts/cmux-next/build-web-bundles.sh", step.inputs)
        self.assertIn("scripts/lib/bun-options.sh", step.inputs)
        self.assertIn("scripts/cmux-next/tests/web-bundles-report-env.test.sh", step.inputs)
        self.assertIn("bash scripts/cmux-next/tests/web-bundles-report-env.test.sh", step.run)

    def test_host_ssh_fingerprints_keeps_reuse_disabled(self) -> None:
        step = self.steps["host-ssh-fingerprints"]
        self.assertIs(step.reuse, False)

    def test_routing_and_markdown_handling(self) -> None:
        trigger_cases = [
            ("fresh-chief-eval-unit", ["Native/OptChat/optchat-chief/measure/chief_health.py"], True),
            ("fresh-chief-eval-unit", ["Native/OptChat/optchat-chief/measure/README-latency.md"], False),
            ("cmux-next-tab-switch-unit", ["scripts/cmux-next/tab_switch_gate.py"], True),
            ("cmux-next-tab-switch-unit", ["README.md"], False),
            ("ext-prompt-unit", ["skills/cmux-extension-author/prompts/composer-slash-command.md"], True),
            ("ext-prompt-unit", ["skills/cmux-extension-author/recipes/composer-command.md"], True),
            ("ext-prompt-unit", ["scripts/cmux-next/ext_prompt_palette.py"], True),
            ("ext-prompt-unit", ["README.md"], False),
            ("web-bundles-report-env-unit", ["scripts/cmux-next/build-web-bundles.sh"], True),
            ("web-bundles-report-env-unit", ["scripts/lib/bun-options.sh"], True),
            ("web-bundles-report-env-unit", ["README.md"], False),
        ]
        for step_name, changed, expected in trigger_cases:
            with self.subTest(step=step_name, changed=changed):
                selected = set(ci_steps.route(self.table, changed, tier="push").get("linux", []))
                if expected:
                    self.assertIn(step_name, selected)
                else:
                    self.assertNotIn(step_name, selected)


if __name__ == "__main__":
    unittest.main()
