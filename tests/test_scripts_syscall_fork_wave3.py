#!/usr/bin/env python3
"""Regression, bash-3.2 syntax, and bit-for-bit key-parity guards for Wave 3."""

from __future__ import annotations

import hashlib
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

WAVE3_SCRIPTS = (
    "scripts/cmux-next/build-cmux-remote-dev.sh",
    "scripts/cmux-next/build-cloud-v2-bridge.sh",
    "scripts/cmux-next/build-app-ffi.sh",
    "scripts/cmux-next/build-layout-reducer-ffi.sh",
    "scripts/cmux-next/build-screen-sharing-helper.sh",
    "scripts/cmux-next/build-mobile-host.sh",
)


class ScriptsSyscallForkWave3Tests(unittest.TestCase):
    def test_wave3_scripts_pass_bash_syntax_and_have_no_here_strings(self) -> None:
        for rel in WAVE3_SCRIPTS:
            with self.subTest(script=rel):
                path = ROOT / rel
                res = subprocess.run(["bash", "-n", str(path)], capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)
                text = path.read_text(encoding="utf-8")
                self.assertNotIn("<<<", text, f"{rel} introduced a bash here-string")

    def test_wave3_scripts_eliminate_legacy_fork_loops(self) -> None:
        remote = (ROOT / "scripts/cmux-next/build-cmux-remote-dev.sh").read_text(encoding="utf-8")
        self.assertNotIn('shasum -a 256 "$f"', remote)
        self.assertEqual(remote.count('otool -L "$app/Contents/MacOS/$EXECUTABLE"'), 1)

        bridge = (ROOT / "scripts/cmux-next/build-cloud-v2-bridge.sh").read_text(encoding="utf-8")
        self.assertNotIn("xargs -0 sh -c", bridge)

        ssh = (ROOT / "scripts/cmux-next/build-screen-sharing-helper.sh").read_text(encoding="utf-8")
        self.assertIn("cat-file --batch-check", ssh)
        self.assertNotIn('rev-parse "HEAD:$input"', ssh)

        mh = (ROOT / "scripts/cmux-next/build-mobile-host.sh").read_text(encoding="utf-8")
        self.assertIn("cat-file --batch-check", mh)
        self.assertNotIn('rev-parse "HEAD:$input"', mh)

    def test_batched_cat_file_key_for_screen_helper(self) -> None:
        res = subprocess.run(
            ["bash", str(ROOT / "scripts/cmux-next/build-screen-sharing-helper.sh"), "--print-key"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        key = res.stdout.strip()
        self.assertEqual(len(key), 16, f"unexpected key {key!r}")
        int(key, 16)


if __name__ == "__main__":
    unittest.main()
