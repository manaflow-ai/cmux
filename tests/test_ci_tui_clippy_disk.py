"""The clippy job declares its Rust target disk need before pool cache restores."""

from __future__ import annotations

import pathlib
import unittest

import yaml


ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-spec.yml"


class ClippyDiskReservationTest(unittest.TestCase):
    def setUp(self) -> None:
        self.steps = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["clippy"]["steps"]

    def test_clippy_declares_rust_disk_need_before_any_target_restore(self) -> None:
        name = "Make room for clippy on a pool runner"
        index = next(i for i, step in enumerate(self.steps) if step.get("name") == name)
        step = self.steps[index]
        self.assertEqual(step["if"], "${{ runner.os == 'Linux' && runner.environment == 'self-hosted' }}")
        self.assertIn("bash scripts/ci/tests/pool-disk-need.test.sh", step["run"])
        self.assertIn("bash scripts/ci/pool-disk-need.sh 36", step["run"])

        restore_names = {
            "Mount the warm clippy target (feat-cmux-next push, commits)",
            "Mount the warm clippy target (other runs, read-only)",
            "Locate the pool warm clippy target",
            "Cache cargo build",
            "Restore the cargo build from R2",
            "Restore the cargo registry from R2",
        }
        restore_indexes = [i for i, item in enumerate(self.steps) if item.get("name") in restore_names]
        self.assertTrue(restore_indexes)
        self.assertLess(index, min(restore_indexes))


if __name__ == "__main__":
    unittest.main()
