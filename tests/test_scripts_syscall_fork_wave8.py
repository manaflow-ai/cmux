#!/usr/bin/env python3
"""Regression & functional parity tests for Scripts Syscall, fork+exec & CoW Wave 8."""

from __future__ import annotations

import os
import plistlib
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WAVE8_SCRIPTS = (
    "scripts/reload.sh",
    "scripts/cmux-next/sign-cmux-remote-dev.sh",
    "scripts/cmux-next/sign-files-host-dev.sh",
)


def _active_code(rel: str) -> str:
    lines = (ROOT / rel).read_text(encoding="utf-8").splitlines()
    return "\n".join(line for line in lines if not line.lstrip().startswith("#"))


class ScriptsSyscallForkWave8Tests(unittest.TestCase):
    def test_wave8_scripts_parse_cleanly_and_have_no_here_strings(self) -> None:
        for rel in WAVE8_SCRIPTS:
            with self.subTest(script=rel):
                res = subprocess.run(["bash", "-n", str(ROOT / rel)], capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertNotIn("<<<", _active_code(rel))

    def test_reload_sh_uses_scandir_and_single_plistlib_launch_plist(self) -> None:
        code = _active_code("scripts/reload.sh")
        self.assertIn("os.scandir(dd_root)", code)
        self.assertNotIn("| xargs -0 /usr/bin/stat -f", code)
        self.assertNotIn("/usr/bin/plutil -create xml1", code)
        self.assertNotIn('/usr/bin/plutil -insert "ProgramArguments.', code)
        self.assertIn("plistlib.dump(payload, f, fmt=plistlib.FMT_XML)", code)

    def test_sign_dev_scripts_eliminate_perl_shasum_and_plistbuddy(self) -> None:
        for rel in ("scripts/cmux-next/sign-cmux-remote-dev.sh", "scripts/cmux-next/sign-files-host-dev.sh"):
            with self.subTest(script=rel):
                code = _active_code(rel)
                self.assertNotIn("shasum", code)
                self.assertNotIn("/usr/libexec/PlistBuddy", code)
                self.assertNotIn("codesign -dv ", code)
                self.assertIn("hashlib.sha256", code)
                self.assertIn("plistlib", code)

    def test_reload_launch_plist_writer_outputs_exact_0600_xml_plist(self) -> None:
        reload_src = (ROOT / "scripts/reload.sh").read_text(encoding="utf-8")
        marker = "plist_path, label, log_path, home_val, shell_val, tmpdir_val, ssh_sock = sys.argv[1:8]"
        start = reload_src.index("import os, plistlib, pwd, sys", reload_src.index("TAG_LAUNCH_PLIST=") )
        end = reload_src.index("\nPY", start)
        py_body = reload_src[start:end]
        self.assertIn(marker, py_body)
        with tempfile.TemporaryDirectory() as td:
            plist_path = Path(td) / "com.cmux.test.plist"
            log_path = Path(td) / "launch.out"
            res = subprocess.run(
                [
                    "python3", "-I", "-c", py_body,
                    str(plist_path), "com.cmux.test", str(log_path),
                    "/tmp/home", "/bin/zsh", "/tmp", "/tmp/ssh.sock",
                    "CMUX_SOCKET_PATH=/tmp/test.sock", "CMUXD_UNIX_PATH=/tmp/cmuxd.sock",
                    "/Applications/cmux.app/Contents/MacOS/cmux",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(res.returncode, 0)
            self.assertEqual(stat.S_IMODE(plist_path.stat().st_mode), 0o600)
            with open(plist_path, "rb") as f:
                doc = plistlib.load(f)
            self.assertEqual(doc["Label"], "com.cmux.test")
            self.assertTrue(doc["RunAtLoad"])
            self.assertFalse(doc["KeepAlive"])
            self.assertEqual(doc["ProcessType"], "Interactive")
            self.assertEqual(doc["StandardOutPath"], str(log_path))
            self.assertEqual(doc["StandardErrorPath"], str(log_path))
            self.assertEqual(doc["ProgramArguments"][:3], ["/usr/bin/env", "-i", "HOME=/tmp/home"])
            self.assertIn("SSH_AUTH_SOCK=/tmp/ssh.sock", doc["ProgramArguments"])
            self.assertIn("CMUX_SOCKET_PATH=/tmp/test.sock", doc["ProgramArguments"])
            self.assertEqual(doc["ProgramArguments"][-1], "/Applications/cmux.app/Contents/MacOS/cmux")

    def test_reload_derived_data_scandir_picks_newest_app_and_fallback(self) -> None:
        reload_src = (ROOT / "scripts/reload.sh").read_text(encoding="utf-8")
        start = reload_src.index("dd_root, cfg, search_name, fallback_name = sys.argv[1:5]")
        start = reload_src.rindex("import os, sys", 0, start)
        end = reload_src.index("\nPY", start)
        py_body = reload_src[start:end]
        with tempfile.TemporaryDirectory() as td:
            dd = Path(td) / "DerivedData"
            old_app = dd / "cmux-old/Build/Products/Debug/cmux DEV.app/Contents/MacOS/cmux DEV"
            new_app = dd / "cmux-new/Build/Products/Debug/cmux DEV.app/Contents/MacOS/cmux DEV"
            old_app.parent.mkdir(parents=True)
            new_app.parent.mkdir(parents=True)
            old_app.write_bytes(b"old")
            new_app.write_bytes(b"new")
            os.utime(old_app, (1000, 1000))
            os.utime(new_app, (2000, 2000))
            r = subprocess.run(
                ["python3", "-I", "-c", py_body, str(dd), "Debug", "cmux DEV", "cmux"],
                capture_output=True,
                text=True,
                check=True,
            )
            app_path, exe = r.stdout.rstrip("\n").split("\t")
            self.assertEqual(app_path, str(dd / "cmux-new/Build/Products/Debug/cmux DEV.app"))
            self.assertEqual(exe, "cmux DEV")


if __name__ == "__main__":
    unittest.main()
