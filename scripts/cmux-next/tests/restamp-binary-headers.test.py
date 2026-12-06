#!/usr/bin/env python3
"""restamp-binary-headers.py: a binary-target header that differs from the kept DerivedData's copy gets a fresh
mtime (the build then rebuilds its module); an unchanged one, or one no build copied yet, keeps its mtime.

Run: python3 -I scripts/cmux-next/tests/restamp-binary-headers.test.py
"""
import os
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "..", "restamp-binary-headers.py")
OLD = time.mktime((2026, 12, 4, 1, 0, 0, 0, 0, -1))


def write(path, text, mtime=OLD):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    os.utime(path, (mtime, mtime))


class RestampTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dd = os.path.join(self.tmp.name, "dd")
        self.slice = os.path.join(self.dd, "SourcePackages", "artifacts", "cmuxnext", "CCmuxAppFFI",
                                  "CCmuxAppFFI.xcframework", "macos-arm64", "Headers")
        self.include = os.path.join(self.dd, "Build", "Products", "Debug", "include")

    def tearDown(self):
        self.tmp.cleanup()

    def run_tool(self, *extra):
        out = subprocess.run([sys.executable, "-I", TOOL, self.dd, *extra], check=True,
                             capture_output=True, text=True).stdout
        return out.strip()

    def test_changed_header_gets_fresh_mtime(self):
        art = os.path.join(self.slice, "CCmuxPaletteRankerFFI", "cmux_palette_ranker.h")
        write(art, "int old_api(void);\n")
        write(os.path.join(self.include, "CCmuxPaletteRankerFFI", "cmux_palette_ranker.h"),
              "int old_api(void);\nint new_api(void);\n", mtime=time.time())
        before = time.time() - 1
        self.assertEqual(self.run_tool(), "restamp-binary-headers: 1 (CCmuxPaletteRankerFFI/cmux_palette_ranker.h)")
        self.assertGreater(os.stat(art).st_mtime, before)

    def test_unchanged_or_unbuilt_header_keeps_mtime(self):
        same = os.path.join(self.slice, "CCmuxMotionFFI", "cmux_motion_ffi.h")
        unbuilt = os.path.join(self.slice, "CCmuxHomeFFI", "module.modulemap")
        write(same, "int m(void);\n")
        write(os.path.join(self.include, "CCmuxMotionFFI", "cmux_motion_ffi.h"), "int m(void);\n", mtime=time.time())
        write(unbuilt, "module CCmuxHomeFFI {}\n")
        self.assertEqual(self.run_tool(), "restamp-binary-headers: 0")
        self.assertEqual(os.stat(same).st_mtime, OLD)
        self.assertEqual(os.stat(unbuilt).st_mtime, OLD)

    def test_cloned_source_packages_and_no_kept_build(self):
        self.assertEqual(self.run_tool(), "restamp-binary-headers: 0 (no kept build or no artifacts)")
        spm = os.path.join(self.tmp.name, "spm")
        art = os.path.join(spm, "artifacts", "x", "X", "X.xcframework", "macos-arm64", "Headers", "CX", "x.h")
        write(art, "a\n")
        write(os.path.join(self.include, "CX", "x.h"), "b\n")
        self.assertEqual(self.run_tool("--source-packages", spm), "restamp-binary-headers: 1 (CX/x.h)")


if __name__ == "__main__":
    unittest.main()
