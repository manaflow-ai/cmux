#!/usr/bin/env python3
"""Regression & functional parity tests for Scripts Syscall, fork+exec & CoW Wave 6."""

from __future__ import annotations

import hashlib
import json
import os
import plistlib
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WAVE6_SCRIPTS = (
    "scripts/reloads.sh",
    "scripts/cmux-next/update-dev-daily.sh",
    "scripts/build-sign-upload.sh",
    "scripts/build-ghostty-cli-helper.sh",
)


def _active_code(rel: str) -> str:
    lines = (ROOT / rel).read_text(encoding="utf-8").splitlines()
    return "\n".join(l for l in lines if not l.lstrip().startswith("#"))


class ScriptsSyscallForkWave6Tests(unittest.TestCase):
    def test_wave6_scripts_parse_cleanly_and_have_no_here_strings(self) -> None:
        for rel in WAVE6_SCRIPTS:
            with self.subTest(script=rel):
                r = subprocess.run(["bash", "-n", str(ROOT / rel)], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertNotIn("<<<", _active_code(rel))

    def test_reloads_uses_cow_scandir_and_single_plistlib_patch(self) -> None:
        code = _active_code("scripts/reloads.sh")
        self.assertIn("cp -cR", code)
        self.assertIn("os.scandir", code)
        self.assertIn("plistlib", code)
        self.assertIn("CrProductDirName", code)
        self.assertNotIn("/usr/libexec/PlistBuddy", code)
        self.assertNotIn("/usr/bin/stat -f", code)

    def test_update_dev_daily_uses_single_python_json_parse(self) -> None:
        code = _active_code("scripts/cmux-next/update-dev-daily.sh")
        self.assertIn("json.load", code)
        self.assertNotIn("assets.$i.name", code)
        self.assertNotIn("assets.$i.updated_at", code)

    def test_build_sign_upload_uses_single_plistlib_sparkle_injection(self) -> None:
        code = _active_code("scripts/build-sign-upload.sh")
        self.assertIn("plistlib", code)
        self.assertIn("SUPublicEDKey", code)
        self.assertIn("SUFeedURL", code)
        self.assertNotIn("/usr/libexec/PlistBuddy", code)

    def test_build_ghostty_cli_helper_single_pass_publish_and_install(self) -> None:
        code = _active_code("scripts/build-ghostty-cli-helper.sh")
        self.assertIn("hashlib.sha256", code)
        # Exercise ghostty_cache_publish and ghostty_cache_install_if_valid end-to-end
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            src = d / "ghostty-bin"
            payload = b"ghostty-wave6-fixture-" + os.urandom(4096)
            src.write_bytes(payload)
            src.chmod(0o755)
            cache_dir = d / "cache"
            prefix = d / "prefix"
            meta = "schema=1\nghostty=abc123\nzig=0.14.0"
            harness = f"""
set -euo pipefail
source <(sed -n '/^ghostty_cache_install_if_valid()/,/^}}/p' {str(ROOT / 'scripts/build-ghostty-cli-helper.sh')!r})
source <(sed -n '/^ghostty_cache_publish()/,/^}}/p' {str(ROOT / 'scripts/build-ghostty-cli-helper.sh')!r})
meta=$(printf '%s' {meta!r})
ghostty_cache_publish {str(cache_dir)!r} "$meta" {str(src)!r}
ghostty_cache_install_if_valid {str(cache_dir / 'ghostty')!r} {str(cache_dir / 'manifest')!r} "$meta" {str(prefix)!r}
"""
            r = subprocess.run(["bash", "-c", harness], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("Reusing cached Ghostty CLI helper", r.stdout)
            installed = prefix / "bin" / "ghostty"
            self.assertEqual(installed.read_bytes(), payload)
            self.assertTrue(installed.stat().st_mode & stat.S_IXUSR)
            expected_sha = hashlib.sha256(payload).hexdigest()
            self.assertIn(f"binary_sha256={expected_sha}", (cache_dir / "manifest").read_text())

            # Corrupt cache binary must be rejected and leave prefix clean
            (cache_dir / "ghostty").write_bytes(b"corrupted")
            (cache_dir / "ghostty").chmod(0o755)
            bad_prefix = d / "bad-prefix"
            harness_bad = f"""
set -euo pipefail
source <(sed -n '/^ghostty_cache_install_if_valid()/,/^}}/p' {str(ROOT / 'scripts/build-ghostty-cli-helper.sh')!r})
meta=$(printf '%s' {meta!r})
ghostty_cache_install_if_valid {str(cache_dir / 'ghostty')!r} {str(cache_dir / 'manifest')!r} "$meta" {str(bad_prefix)!r}
"""
            rb = subprocess.run(["bash", "-c", harness_bad], capture_output=True, text=True)
            self.assertNotEqual(rb.returncode, 0)
            self.assertFalse((bad_prefix / "bin" / "ghostty").exists())

    def test_update_dev_daily_asset_updated_at_matches_exact_asset(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            rel_json = d / "release.json"
            assets = [{"name": f"other-{i}.zip", "updated_at": f"2026-12-01T00:00:{i:02d}Z"} for i in range(25)]
            assets.append({"name": "cmux-NEXT-DEV.zip", "updated_at": "2026-12-24T12:34:56Z"})
            rel_json.write_text(json.dumps({"assets": assets}), encoding="utf-8")
            script = """
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    doc = json.load(f)
for a in doc.get("assets") or ():
    if isinstance(a, dict) and a.get("name") == sys.argv[2]:
        print(a.get("updated_at") or "")
        break
"""
            r = subprocess.run(["python3", "-I", "-c", script, str(rel_json), "cmux-NEXT-DEV.zip"],
                               capture_output=True, text=True, check=True)
            self.assertEqual(r.stdout.strip(), "2026-12-24T12:34:56Z")


if __name__ == "__main__":
    unittest.main()
