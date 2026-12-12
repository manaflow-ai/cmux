#!/usr/bin/env python3
"""Check the build stamp used to validate the candidate daemon before a swap."""

import importlib.util
import unittest
from pathlib import Path
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[3] / "scripts/cmux-next/daemon-swap-check.py"
SPEC = importlib.util.spec_from_file_location("daemon_swap_check", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
swap = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(swap)


class BuildIdentityTests(unittest.TestCase):
    def test_clean_binary_stamps_match_the_expected_commit(self):
        sha = "41bae98b0df18b99b3c7a214fc533839a2772e32"
        for binary_name, line in (
            ("acpmux", "acpmux 2.0.0 (41bae98b0 2026-12-10)"),
            ("cmux-tui-host", "cmux-tui-host 41bae98b0"),
        ):
            with self.subTest(binary=binary_name), patch.object(swap, "version", return_value=line):
                stamp = swap.build_identity(Path(binary_name), cli=False)
                self.assertEqual(stamp, "41bae98b0")
                self.assertEqual(swap.wrong_identity([{"name": binary_name, "build_identity": stamp}], sha), [])

    def test_acpmux_dirty_mismatched_or_missing_stamp_fails_validation(self):
        for line, expected_stamp in (
            ("acpmux 2.0.0 (41bae98b0-dirty.abc 2026-12-10)", "41bae98b0-dirty.abc"),
            ("acpmux 2.0.0 (badc0ffee 2026-12-10)", "badc0ffee"),
            ("acpmux 2.0.0", "?"),
        ):
            with self.subTest(line=line), patch.object(swap, "version", return_value=line):
                stamp = swap.build_identity(Path("acpmux"), cli=False)
                self.assertEqual(stamp, expected_stamp)
                self.assertTrue(swap.wrong_identity([{"name": "acpmux", "build_identity": stamp}], "41bae98b0"))


if __name__ == "__main__":
    unittest.main()
