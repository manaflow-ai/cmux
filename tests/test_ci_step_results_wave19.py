#!/usr/bin/env python3
"""Step-Results Wave 19 guards: dead-write reuse=false & cdn/vm ignore closures."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ci_steps  # noqa: E402


class StepResultsWave19Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci/steps.toml")

    def test_zero_hit_diff_and_full_tree_steps_disable_dead_cache_writes(self) -> None:
        for name in (
            "security-holes",
            "web-tests-affected",
            "top-level-map",
            "tooling-tests-1",
            "tooling-tests-2",
            "tooling-tests-3",
            "tooling-tests-4",
            "tooling-tests-5",
        ):
            with self.subTest(step=name):
                step = self.table.steps[name]
                self.assertFalse(step.reuse, f"{name} should set reuse = false")
                self.assertFalse(ci_steps.reusable(step))

    def test_cdn_user_agent_ignores_unrelated_tests_but_keys_real_sources(self) -> None:
        step = self.table.steps["cdn-user-agent"]
        base = [("tests/test_ci_cdn_user_agent.py", "100644", "1"), ("scripts/ci/foo.py", "100644", "1")]

        def k(extra: list[tuple[str, str, str]]) -> str:
            return ci_steps.step_key(step, self.table, base + extra, "t", None, {})

        # Unrelated test files skipped by tracked() must not move the key.
        for ignored in ("tests/test_other.py", "tests_v2/fixture.json", "scripts/test_helper.py", "scripts/foo_test.py"):
            with self.subTest(ignored=ignored):
                self.assertEqual(k([(ignored, "100644", "a")]), k([(ignored, "100644", "b")]))

        # Real sources and test_ci_cdn_user_agent.py itself must still move the key.
        for kept in ("scripts/ci/bar.py", "config/endpoints.json"):
            with self.subTest(kept=kept):
                self.assertNotEqual(k([(kept, "100644", "a")]), k([(kept, "100644", "b")]))
        self.assertNotEqual(
            ci_steps.step_key(step, self.table, [("tests/test_ci_cdn_user_agent.py", "100644", "a")], "t", None, {}),
            ci_steps.step_key(step, self.table, [("tests/test_ci_cdn_user_agent.py", "100644", "b")], "t", None, {}),
        )

    def test_vm_image_steps_ignore_markdown(self) -> None:
        for name in ("vm-image-pins", "cloud-vm-image-lock"):
            with self.subTest(step=name):
                step = self.table.steps[name]
                self.assertIn("**/*.md", step.ignore)
                self.assertFalse(ci_steps.routed(step, ["images/cmux-vm/README.md"]))
                self.assertTrue(ci_steps.routed(step, ["images/cmux-vm/inputs.lock.json"]))


if __name__ == "__main__":
    unittest.main()
