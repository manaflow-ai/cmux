#!/usr/bin/env python3
"""Regression & syntax guards for scripts/cmux-next syscall/fork+exec wave 2."""

from __future__ import annotations

import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

WAVE2_SCRIPTS = (
    "scripts/cmux-next/bundle-ublock.sh",
    "scripts/cmux-next/bundle-screen-sharing-helper.sh",
    "scripts/cmux-next/bundle-share-extension.sh",
    "scripts/cmux-next/bundle-mediaremote-adapter.sh",
    "scripts/cmux-next/build-cef-shim.sh",
)


class ScriptsSyscallForkWave2Tests(unittest.TestCase):
    def test_wave2_scripts_pass_bash_syntax_and_have_no_here_strings(self) -> None:
        for rel in WAVE2_SCRIPTS:
            with self.subTest(script=rel):
                path = ROOT / rel
                res = subprocess.run(["bash", "-n", str(path)], capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)
                text = path.read_text(encoding="utf-8")
                self.assertNotIn("<<<", text, f"{rel} introduced a bash here-string")

    def test_wave2_scripts_eliminate_legacy_hash_subshells(self) -> None:
        ublock = (ROOT / "scripts/cmux-next/bundle-ublock.sh").read_text(encoding="utf-8")
        self.assertIn("ublock_cache_eval", ublock)
        self.assertNotIn("ublock_input_key()", ublock)

        ssh = (ROOT / "scripts/cmux-next/bundle-screen-sharing-helper.sh").read_text(encoding="utf-8")
        self.assertIn("screen_helper_cache_eval", ssh)
        self.assertNotIn("screen_helper_input_key()", ssh)

        mr = (ROOT / "scripts/cmux-next/bundle-mediaremote-adapter.sh").read_text(encoding="utf-8")
        self.assertNotIn("hash_files_nul()", mr)

        cef = (ROOT / "scripts/cmux-next/build-cef-shim.sh").read_text(encoding="utf-8")
        self.assertNotIn("sdk_sig()", cef)


if __name__ == "__main__":
    unittest.main()
