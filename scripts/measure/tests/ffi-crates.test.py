#!/usr/bin/env python3
"""Exercise the same nm input and text report used by the Linux FFI bench."""
from pathlib import Path
import subprocess
import sys
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "ffi_crates.py"


class FfiCratesTest(unittest.TestCase):
    def test_aliases_share_code_attribution(self):
        symbols = """
00001000 000186a0 T _ZN4demo3fooe
00001000 000186a0 W cmux_foo_alias
00002000 00030d40 T _RNvC4demobar
00003000 000493e0 T cmux_baz
00004000 00061a80 D static_data
"""
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "10"],
            input=symbols, capture_output=True, text=True, check=True,
        )
        self.assertEqual(
            ["ffi-crate-total 0.600 MB in sized text symbols",
             "ffi-crate    0.300 demo",
             "ffi-crate    0.300 (cmux_ C ABI)"],
            [line for line in result.stdout.splitlines() if line.startswith("ffi-crate")],
        )
        self.assertIn("demo::foo", result.stdout)
        self.assertNotIn("cmux_foo_alias", result.stdout)
        self.assertNotIn("static_data", result.stdout)


if __name__ == "__main__":
    unittest.main()
