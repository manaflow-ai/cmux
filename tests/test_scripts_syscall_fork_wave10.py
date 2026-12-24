#!/usr/bin/env python3
"""Regression & functional parity tests for Scripts Syscall, fork+exec & CoW Wave 10."""

from __future__ import annotations

import hashlib
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WAVE10_SCRIPTS = (
    "scripts/cmux-next/build-app-ffi.sh",
    "scripts/ensure-ghosttykit.sh",
    "scripts/download-prebuilt-ghosttykit.sh",
    "scripts/sparkle_generate_appcast.sh",
)


def _active_code(rel: str) -> str:
    lines = (ROOT / rel).read_text(encoding="utf-8").splitlines()
    return "\n".join(line for line in lines if not line.lstrip().startswith("#"))


class ScriptsSyscallForkWave10Tests(unittest.TestCase):
    def test_wave10_scripts_parse_cleanly_and_have_no_here_strings(self) -> None:
        for rel in WAVE10_SCRIPTS:
            with self.subTest(script=rel):
                res = subprocess.run(["bash", "-n", str(ROOT / rel)], capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertNotIn("<<<", _active_code(rel))

    def test_build_app_ffi_list_exports_matches_legacy_grep_pipeline(self) -> None:
        code = _active_code("scripts/cmux-next/build-app-ffi.sh")
        self.assertNotIn("grep -oE", code)
        self.assertIn("shutil.copy2", code)
        # Run real --list-exports and --list-headers and verify exact parity with legacy grep
        r_hdr = subprocess.run(
            ["bash", str(ROOT / "scripts/cmux-next/build-app-ffi.sh"), "--list-headers"],
            capture_output=True, text=True, check=True,
        )
        headers = [line.split(":", 1)[0] for line in r_hdr.stdout.splitlines() if line.strip()]
        self.assertGreaterEqual(len(headers), 30)
        r_new = subprocess.run(
            ["bash", str(ROOT / "scripts/cmux-next/build-app-ffi.sh"), "--list-exports"],
            capture_output=True, text=True, check=True,
        )
        # Compare against legacy shell grep|tr|sort|sed
        legacy_cmd = r"""for h in "$@"; do grep -oE '\b(cmux_|acpmux_client_|acpmux_page_driver_)[a-z0-9_]+\(' "$h" || true; done | tr -d '(' | LC_ALL=C sort -u | sed 's/^/_/'"""
        r_old = subprocess.run(
            ["bash", "-c", legacy_cmd, "_", *headers],
            capture_output=True, text=True, check=True,
        )
        self.assertEqual(r_new.stdout, r_old.stdout)

    def test_ensure_ghosttykit_zero_fork_bridge_check_and_cow(self) -> None:
        code = _active_code("scripts/ensure-ghosttykit.sh")
        self.assertNotIn("shasum", code)
        self.assertIn("/bin/cp -cR", code)
        self.assertIn('$(<"$RANLIB_STAMP")', code)
        self.assertIn('$(<"$path")', code)

    def test_download_prebuilt_ghosttykit_skips_double_sha256_and_uses_cow(self) -> None:
        code = _active_code("scripts/download-prebuilt-ghosttykit.sh")
        self.assertNotIn("shasum", code)
        self.assertIn("ARCHIVE_VERIFIED_SHA256", code)
        self.assertIn("/bin/cp -c ", code)

    def test_sparkle_generate_appcast_uses_cow_and_zero_fork_basename(self) -> None:
        code = _active_code("scripts/sparkle_generate_appcast.sh")
        self.assertIn("sparkle_cow_cp", code)
        self.assertIn("/bin/cp -c ", code)
        self.assertIn("${previous##*/}", code)


if __name__ == "__main__":
    unittest.main()
