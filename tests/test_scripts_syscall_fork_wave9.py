#!/usr/bin/env python3
"""Regression & functional parity tests for Scripts Syscall, fork+exec & CoW Wave 9."""

from __future__ import annotations

import os
import plistlib
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def _active_code(rel: str) -> str:
    lines = (ROOT / rel).read_text(encoding="utf-8").splitlines()
    return "\n".join(line for line in lines if not line.lstrip().startswith("#"))


class ScriptsSyscallForkWave9Tests(unittest.TestCase):
    def test_wave9_scripts_parse_cleanly_and_have_no_here_strings(self) -> None:
        r = subprocess.run(["bash", "-n", str(ROOT / "scripts/strip-release-bundle.sh")], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("<<<", _active_code("scripts/strip-release-bundle.sh"))
        r2 = subprocess.run(["python3", "-m", "py_compile", str(ROOT / "scripts/find-atom-info-macho.py")], capture_output=True, text=True)
        self.assertEqual(r2.returncode, 0, r2.stderr)

    def test_strip_release_bundle_uses_unified_scandir_and_magic_detection(self) -> None:
        code = _active_code("scripts/strip-release-bundle.sh")
        self.assertIn("MACHO_MAGICS", code)
        self.assertIn("os.scandir", code)
        self.assertIn("ThreadPoolExecutor", code)
        self.assertNotIn("| sort -z", code)
        self.assertNotIn("grep -q 'Mach-O'", code)

    def test_find_atom_info_uses_scandir_and_extension_pruning(self) -> None:
        code = _active_code("scripts/find-atom-info-macho.py")
        self.assertIn("os.scandir", code)
        self.assertIn("_NON_MACHO_EXTS", code)
        self.assertNotIn("os.walk", code)

    def test_default_macho_magic_detection_without_file_tool_override(self) -> None:
        """Production path (CMUX_FILE_TOOL unset) detects 4-byte Mach-O magic in-process and skips non-Mach-O scripts."""
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            app = d / "cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources/bin").mkdir(parents=True)
            (app / "Contents/Frameworks/Mergeable.framework/Versions/A").mkdir(parents=True)
            # Fake 64-bit Mach-O binary (MH_MAGIC_64 = 0xfeedfacf little-endian)
            macho_bin = app / "Contents/MacOS/cmux"
            macho_bin.write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 64)
            macho_bin.chmod(0o755)
            # Non-Mach-O executable shell script must be skipped
            sh_bin = app / "Contents/Resources/bin/helper-script"
            sh_bin.write_bytes(b"#!/bin/sh\nexit 0\n")
            sh_bin.chmod(0o755)
            # Fake Mach-O with LC_ATOM_INFO (0x36) in Frameworks
            atom_bin = app / "Contents/Frameworks/Mergeable.framework/Versions/A/Mergeable"
            header = struct.pack("<IIIIIIII", 0xFEEDFACF, 0, 0, 0, 1, 8, 0, 0)
            load_cmd = struct.pack("<II", 0x36, 8)
            atom_bin.write_bytes(header + load_cmd)
            atom_bin.chmod(0o755)
            # A .strings UTF-16 XML file
            sdir = app / "Contents/Resources/en.lproj"
            sdir.mkdir(parents=True)
            xml = plistlib.dumps({"Hello": "World"}, fmt=plistlib.FMT_XML).decode("utf-8")
            (sdir / "Localizable.strings").write_bytes(b"\xff\xfe" + xml.encode("utf-16-le"))

            strip_log = d / "strip.log"
            fake_strip = d / "fake-strip"
            fake_strip.write_text("#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$STRIP_LOG\"\n", encoding="utf-8")
            fake_strip.chmod(0o755)
            env = dict(os.environ, CMUX_STRIP_TOOL=str(fake_strip), STRIP_LOG=str(strip_log))
            env.pop("CMUX_FILE_TOOL", None)
            r = subprocess.run(
                ["bash", str(ROOT / "scripts/strip-release-bundle.sh"), str(app)],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            logged = strip_log.read_text(encoding="utf-8").splitlines()
            self.assertIn(str(macho_bin), logged)
            self.assertIn(f"-S -x -no_atom_info -no_code_signature_warning {atom_bin}", logged)
            self.assertFalse(any("helper-script" in line for line in logged), logged)
            self.assertTrue((sdir / "Localizable.strings").read_bytes().startswith(b"bplist00"))


if __name__ == "__main__":
    unittest.main()
