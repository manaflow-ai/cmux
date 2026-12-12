#!/usr/bin/env python3
"""Hermetic tests for scripts/ci/swift-test-debug-info.sh index-store and debug-info flags."""

from __future__ import annotations

import os
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/swift-test-debug-info.sh"


class SwiftTestDebugInfoTests(unittest.TestCase):
    def source_args(self, **env_overrides: str) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        for key in (
            "CMUX_SWIFT_TEST_DEBUG_INFO",
            "CMUX_SWIFT_TEST_INDEX_STORE",
            "CMUX_SWIFT_SANITIZE",
            "CMUX_CI_CPU_BUDGET",
        ):
            env.pop(key, None)
        env.update(env_overrides)
        return subprocess.run(
            [
                "bash",
                "-c",
                f'source "{SCRIPT}" && printf "%s\\n" "${{swift_test_debug_info_args[@]}}"',
            ],
            env=env,
            capture_output=True,
            text=True,
        )

    def test_bash_syntax_valid(self) -> None:
        res = subprocess.run(["bash", "-n", str(SCRIPT)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_defaults_disable_debug_info_and_index_store(self) -> None:
        res = self.source_args()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.splitlines(), ["-debug-info-format", "none", "--disable-index-store"])

    def test_index_store_on_and_auto(self) -> None:
        res_on = self.source_args(CMUX_SWIFT_TEST_INDEX_STORE="on")
        self.assertEqual(res_on.returncode, 0, res_on.stderr)
        self.assertEqual(res_on.stdout.splitlines(), ["-debug-info-format", "none", "--enable-index-store"])

        res_auto = self.source_args(CMUX_SWIFT_TEST_INDEX_STORE="auto")
        self.assertEqual(res_auto.returncode, 0, res_auto.stderr)
        self.assertEqual(res_auto.stdout.splitlines(), ["-debug-info-format", "none"])

    def test_invalid_index_store_returns_2(self) -> None:
        res = self.source_args(CMUX_SWIFT_TEST_INDEX_STORE="bogus")
        self.assertEqual(res.returncode, 2)
        self.assertIn("CMUX_SWIFT_TEST_INDEX_STORE", res.stderr)

    def test_sanitizer_keeps_dwarf_but_disables_index_store_by_default(self) -> None:
        res = self.source_args(CMUX_SWIFT_SANITIZE="thread")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.splitlines(), ["--disable-index-store"])

    def test_cpu_budget_appends_jobs(self) -> None:
        res = self.source_args(CMUX_CI_CPU_BUDGET="6")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(
            res.stdout.splitlines(),
            ["-debug-info-format", "none", "--disable-index-store", "--jobs", "6"],
        )


if __name__ == "__main__":
    unittest.main()
