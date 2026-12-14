"""The Cargo warm-target workflow passes one private job namespace to every pool step.

The warm-target helper is sourced from cmux-infra, where its behavior tests live. This
cmux-side test covers the workflow wiring that supplies the namespace before each helper
call so concurrent jobs cannot share a Cargo target directory.
"""

from __future__ import annotations

from pathlib import Path
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-build-package.yml"
JOB_NAMESPACE = (
    "${{ steps.stored-key.outputs.tree || github.sha }}-"
    "${{ github.run_id }}-${{ github.run_attempt }}-${{ matrix.target }}"
)
POOL_STEPS = (
    "Locate the slot warm target (fat, aarch64 macOS on Linux)",
    "Locate the persistent Linux target",
    "Build cmux-tui (Linux cross)",
    "Record the warm target",
    "Release the pool warm target",
)


def workflow_steps() -> dict[str, dict]:
    document = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    return {step["name"]: step for step in document["jobs"]["build"]["steps"] if "name" in step}


class WarmTargetWorkflowWiring(unittest.TestCase):
    def test_every_pool_warm_step_uses_the_same_private_job_namespace(self) -> None:
        steps = workflow_steps()
        for name in POOL_STEPS:
            with self.subTest(step=name):
                self.assertEqual(steps[name]["env"]["MACHINE_CHANNEL_WARM_POOL_JOB"], JOB_NAMESPACE)

    def test_namespace_carries_tree_run_attempt_and_target(self) -> None:
        steps = workflow_steps()
        for name in POOL_STEPS:
            with self.subTest(step=name):
                namespace = steps[name]["env"]["MACHINE_CHANNEL_WARM_POOL_JOB"]
                for component in (
                    "steps.stored-key.outputs.tree || github.sha",
                    "github.run_id",
                    "github.run_attempt",
                    "matrix.target",
                ):
                    self.assertIn(component, namespace)

    def test_darwin_locator_supplies_namespace_before_pool_dir(self) -> None:
        step = workflow_steps()["Locate the slot warm target (fat, aarch64 macOS on Linux)"]
        self.assertIn('pool-dir "$WARM_TARGET"', step["run"])
        self.assertEqual(step["env"]["MACHINE_CHANNEL_WARM_POOL_JOB"], JOB_NAMESPACE)


if __name__ == "__main__":
    unittest.main()
