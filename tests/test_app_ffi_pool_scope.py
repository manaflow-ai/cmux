#!/usr/bin/env python3
"""Keep the App FFI release pool isolated from other workflows."""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"


class AppFfiPoolScope(unittest.TestCase):
    def test_only_the_ffi_release_workflow_reads_its_pool(self):
        readers = sorted(
            path.name for path in WORKFLOWS.glob("*.yml")
            if "CI_FFI_RELEASE_POOL" in path.read_text(encoding="utf-8")
        )
        self.assertEqual(readers, ["app-ffi-release.yml"])


if __name__ == "__main__":
    unittest.main()
