#!/usr/bin/env python3
"""Hermetic tests for single-pass tar+sha256 in signer-app-pack.sh and fast sha256 verification in signer-unpack-app.sh."""
from __future__ import annotations

import hashlib
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PACK = ROOT / "scripts/ci/nightly-steps/signer-app-pack.sh"
UNPACK = ROOT / "scripts/ci/nightly-steps/signer-unpack-app.sh"
DMG = ROOT / "scripts/ci/nightly-steps/signer-dmg-image.sh"


class NightlySignerPackUnpackTest(unittest.TestCase):
    def test_bash_syntax_valid(self) -> None:
        for script in (PACK, UNPACK, DMG):
            proc = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, f"{script}: {proc.stderr}")

    def test_pack_single_pass_digest_matches_and_unpack_verifies_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            work = tmp / "work"
            app = work / "cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            plist = app / "Contents/Info.plist"
            plist.write_text("<plist><dict><key>CFBundleVersion</key><string>42</string></dict></plist>\n", encoding="utf-8")
            (app / "Contents/MacOS/cmux").write_bytes(b"\x7fELF" + b"payload" * 4096)

            out_file = tmp / "github_output.txt"
            sum_file = tmp / "github_summary.txt"
            out_file.touch()
            sum_file.touch()
            run_dir = tmp / "pack-run"
            run_dir.mkdir()
            env = {
                **os.environ,
                "SIGNER_WORK": str(work),
                "CHANNEL_APP_NAME": "cmux",
                "GITHUB_OUTPUT": str(out_file),
                "GITHUB_STEP_SUMMARY": str(sum_file),
            }
            p = subprocess.run(["bash", str(PACK)], cwd=run_dir, env=env, capture_output=True, text=True)
            self.assertEqual(p.returncode, 0, p.stdout + p.stderr)

            tar_path = run_dir / "signer-out/signed-app.tar"
            self.assertTrue(tar_path.is_file())
            expected_tar_sha = hashlib.sha256(tar_path.read_bytes()).hexdigest()
            expected_plist_sha = hashlib.sha256(plist.read_bytes()).hexdigest()

            kv = dict(line.split("=", 1) for line in out_file.read_text(encoding="utf-8").splitlines() if "=" in line)
            self.assertEqual(kv.get("sha256"), expected_tar_sha)
            self.assertEqual(kv.get("info_sha256"), expected_plist_sha)

            # Unpack with matching digest succeeds
            unpack_dir = tmp / "unpack-run"
            (unpack_dir / "signer-app").mkdir(parents=True)
            (unpack_dir / "signer-app/signed-app.tar").write_bytes(tar_path.read_bytes())
            dest_work = tmp / "unpacked-work"
            p_ok = subprocess.run(
                ["bash", str(UNPACK)],
                cwd=unpack_dir,
                env={**os.environ, "APP_SHA256": expected_tar_sha, "SIGNER_WORK": str(dest_work)},
                capture_output=True,
                text=True,
            )
            self.assertEqual(p_ok.returncode, 0, p_ok.stdout + p_ok.stderr)
            self.assertEqual(
                (dest_work / "cmux.app/Contents/Info.plist").read_text(encoding="utf-8"),
                plist.read_text(encoding="utf-8"),
            )

            # Unpack with mismatched digest fails closed without creating app
            bad_work = tmp / "bad-work"
            p_bad = subprocess.run(
                ["bash", str(UNPACK)],
                cwd=unpack_dir,
                env={**os.environ, "APP_SHA256": "0" * 64, "SIGNER_WORK": str(bad_work)},
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(p_bad.returncode, 0)
            self.assertFalse((bad_work / "cmux.app").exists())


if __name__ == "__main__":
    unittest.main()
