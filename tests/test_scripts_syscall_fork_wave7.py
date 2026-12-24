#!/usr/bin/env python3
"""Regression & functional parity tests for Scripts Syscall, fork+exec & CoW Wave 7."""

from __future__ import annotations

import hashlib
import os
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WAVE7_SCRIPTS = (
    "scripts/cmux-next/embed-cef.sh",
    "scripts/cmux-next/merge-cef-universal.sh",
    "scripts/cmux-next/build-cef-shim.sh",
    "scripts/cmux-next/classic-handoff-rc.sh",
)


def _active_code(rel: str) -> str:
    lines = (ROOT / rel).read_text(encoding="utf-8").splitlines()
    return "\n".join(line for line in lines if not line.lstrip().startswith("#"))


class ScriptsSyscallForkWave7Tests(unittest.TestCase):
    def test_wave7_scripts_parse_cleanly_and_have_no_here_strings(self) -> None:
        for rel in WAVE7_SCRIPTS:
            with self.subTest(script=rel):
                res = subprocess.run(["bash", "-n", str(ROOT / rel)], capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertNotIn("<<<", _active_code(rel))

    def test_embed_cef_uses_cow_batched_prune_and_no_perl_shasum(self) -> None:
        code = _active_code("scripts/cmux-next/embed-cef.sh")
        self.assertNotIn("shasum", code)
        self.assertIn('clone_tree_fast "$cef_dir/$FW_NAME/$item" "$fw/Versions/A/$item"', code)
        self.assertIn('rm -rf "${drop_dirs[@]}"', code)
        self.assertIn('mv "${move_dirs[@]}" "$locales_dest/"', code)
        self.assertIn("/bin/cp -c ", code)
        # Preserve string-matched release-permission guard expectations
        self.assertEqual(code.count('chmod 0644 "$tmp_plist"'), 2)
        self.assertIn('chmod 0644 "$plist"', code)
        self.assertIn('chmod 0644 "$host_app/Contents/Info.plist"', code)

    def test_merge_cef_universal_single_python_exec_and_exact_key_parity(self) -> None:
        code = _active_code("scripts/cmux-next/merge-cef-universal.sh")
        self.assertNotIn("shasum", code)
        self.assertIn("exec /usr/bin/python3 -I", code)
        self.assertIn("os.scandir", code)
        self.assertIn("clonefile", code)

        # Verify key matches the exact legacy shell pipeline byte-for-byte
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            arm = d / "cef-157.0-arm64"
            x86 = d / "cef-157.0-x86_64"
            cache = d / "cache"
            for dist, sha in ((arm, "a" * 64), (x86, "b" * 64)):
                res_dir = dist / "Chromium Embedded Framework.framework" / "Resources"
                res_dir.mkdir(parents=True)
                (res_dir / "icudtl.dat").write_text("same\n", encoding="utf-8")
                (dist / ".verified").write_text(sha, encoding="utf-8")
            script = ROOT / "scripts/cmux-next/merge-cef-universal.sh"
            script_sha = hashlib.sha256(script.read_bytes()).hexdigest()
            legacy_payload = (
                (arm / ".verified").read_bytes()
                + b"\n"
                + (x86 / ".verified").read_bytes()
                + b"\n"
                + b"gpu_shader_cache.bin\n"
                + f"{script_sha}  -\n".encode("ascii")
            )
            expected_key = hashlib.sha256(legacy_payload).hexdigest()[:16]

            r1 = subprocess.run(["bash", str(script), str(arm), str(x86), str(cache)], capture_output=True, text=True)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            out_dir = Path(r1.stdout.strip())
            self.assertEqual(out_dir.name, f"cef-157.0-arm64-universal-{expected_key}")
            self.assertIn("merging CEF", r1.stderr)

            # Second call hits warm cache without merging
            r2 = subprocess.run(["bash", str(script), str(arm), str(x86), str(cache)], capture_output=True, text=True)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(r2.stdout.strip(), r1.stdout.strip())
            self.assertNotIn("merging CEF", r2.stderr)

    def test_build_cef_shim_eliminates_perl_shasum_and_cat_forks(self) -> None:
        code = _active_code("scripts/cmux-next/build-cef-shim.sh")
        self.assertNotIn("shasum", code)
        self.assertIn("read -r ABI_ID wrapper_key key", code)
        self.assertIn('$(<"$1/.wrapper-key")', code)
        self.assertIn('$(<"$1/.build-key")', code)

    def test_classic_handoff_rc_uses_cow_and_single_plistlib(self) -> None:
        code = _active_code("scripts/cmux-next/classic-handoff-rc.sh")
        self.assertNotIn("/usr/libexec/PlistBuddy", code)
        self.assertNotIn("plutil", code)
        self.assertIn("plistlib", code)
        self.assertIn("/bin/cp -cR", code)

        # Functional test: status reads all 4 Info.plist fields in one plistlib pass
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            app = d / "cmux.app"
            (app / "Contents").mkdir(parents=True)
            plist_path = app / "Contents/Info.plist"
            with open(plist_path, "wb") as f:
                plistlib.dump(
                    {
                        "CFBundleIdentifier": "com.cmuxterm.app",
                        "CFBundleShortVersionString": "0.65.2",
                        "CFBundleVersion": "652",
                        "SUFeedURL": "https://example.test/appcast.xml",
                    },
                    f,
                    fmt=plistlib.FMT_XML,
                )
            stub_bin = d / "bin"
            stub_bin.mkdir()
            cs = stub_bin / "codesign"
            cs.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            cs.chmod(0o755)
            env = dict(os.environ, PATH=f"{stub_bin}:{os.environ.get('PATH', '')}", HOME=str(d))
            r = subprocess.run(
                ["bash", str(ROOT / "scripts/cmux-next/classic-handoff-rc.sh"), "status", "--app", str(app)],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("bundle:    com.cmuxterm.app 0.65.2 (build 652)", r.stdout)
            self.assertIn("feed:      https://example.test/appcast.xml", r.stdout)

    def test_embed_cef_prune_locales_batched_on_228_dirs(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            res_dir = Path(td) / "Resources"
            res_dir.mkdir()
            keep_locales = ("en", "ja", "fr", "zh_CN", "es_419")
            for loc in keep_locales:
                (res_dir / f"{loc}.lproj").mkdir()
            for i in range(223):
                (res_dir / f"drop_{i:03d}.lproj").mkdir()
            harness = f"""
set -euo pipefail
source {str(ROOT / 'scripts/cmux-next/cef-locale-allowlist.sh')!r}
CEF_LOCALE_ALLOWLIST="$(cef_chromium_locales)"
source <(sed -n '/^keep_cef_locale()/,/^}}/p' {str(ROOT / 'scripts/cmux-next/embed-cef.sh')!r})
source <(sed -n '/^prune_cef_locales()/,/^}}/p' {str(ROOT / 'scripts/cmux-next/embed-cef.sh')!r})
prune_cef_locales {str(res_dir)!r}
"""
            r = subprocess.run(["bash", "-c", harness], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            remaining = sorted(p.name for p in res_dir.iterdir())
            self.assertEqual(remaining, sorted(f"{loc}.lproj" for loc in keep_locales))


if __name__ == "__main__":
    unittest.main()
