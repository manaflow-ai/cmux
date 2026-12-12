#!/usr/bin/env python3
"""scripts/live-code/lib/why_unexported.py: the census a live code build's 0-export failure prints."""
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), ".."))
TOOL = os.path.join(ROOT, "scripts", "live-code", "lib", "why_unexported.py")


def run(mode, stdin):
    return subprocess.run([sys.executable, "-I", TOOL, mode], input=stdin.encode(),
                          capture_output=True, check=True).stdout.decode()


class Symbols(unittest.TestCase):
    def test_counts_locals_swift_and_modules(self):
        out = run("symbols", "\n".join([
            "0000000100000000 T __mh_execute_header",
            "0000000100001000 t _$s11CmuxNextApp4mainyyF",
            "0000000100002000 t _$s11CmuxNextApp3runyyF",
            "0000000100003000 T _$s8Settings4loadyyF",
        ]))
        self.assertIn("4 symbols, 2 local, 3 Swift", out)
        self.assertIn("CmuxNextApp 2, Settings 1", out)
        self.assertNotIn("stripped", out)

    def test_no_locals_reads_as_stripped(self):
        out = run("symbols", "0000000100000000 T __mh_execute_header\n0000000100000010 W __ZN12ExampleAsset1fEv\n")
        self.assertIn("2 symbols, 0 local (stripped), 0 Swift", out)
        self.assertIn("by count: none", out)


class LinkInputs(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        d = self.tmp.name
        self.bc = os.path.join(d, "CmuxNextApp.o")
        self.obj = os.path.join(d, "Other.o")
        open(self.bc, "wb").write(b"\xde\xc0\x17\x0b rest")
        open(self.obj, "wb").write(b"\xcf\xfa\xed\xfe rest")
        self.filelist = os.path.join(d, "cmux-next-exe.LinkFileList")
        open(self.filelist, "w").write(f"{self.bc}\n{self.obj}\n")

    def tearDown(self):
        self.tmp.cleanup()

    def test_filelist_with_a_dir_suffix(self):
        out = run("link-inputs", f"ld -filelist {self.filelist},/ -o /x/cmux-next-exe")
        self.assertIn("2 inputs, 1 LLVM bitcode", out)
        self.assertIn("inputs naming CmuxNextApp: 1", out)
        self.assertIn("bitcode: CmuxNextApp.o", out)

    def test_filelist_inside_a_response_file(self):
        rsp = os.path.join(self.tmp.name, "link.resp")
        open(rsp, "w").write(f"-target arm64-apple-macos14 -filelist {self.filelist}\n")
        out = run("link-inputs", f"clang @{rsp} -o /x/cmux-next-exe")
        self.assertIn("2 inputs, 1 LLVM bitcode", out)

    def test_no_file_list_says_which_forms_it_saw(self):
        out = run("link-inputs", "clang -o /x/cmux-next-exe")
        self.assertIn("none read (forms on the line: none)", out)


if __name__ == "__main__":
    unittest.main()
