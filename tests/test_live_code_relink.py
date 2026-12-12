"""scripts/live-code/lib/relink.py: the logged link run alone with the new interposable list."""
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

RELINK = Path(__file__).resolve().parents[1] / "scripts/live-code/lib/relink.py"


class Relink(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.app = self.dir / "dd" / "cmux DEV.app" / "Contents" / "MacOS"
        self.app.mkdir(parents=True)
        self.exe = self.app / "cmux DEV"
        # A stand-in linker: it records its argv and writes its -o.
        self.ld = self.dir / "fake ld"
        self.ld.write_text("#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$RECORD\"\nwhile [ $# -gt 0 ]; do [ \"$1\" = -o ] && : > \"$2\"; shift; done\n")
        self.ld.chmod(self.ld.stat().st_mode | stat.S_IEXEC)
        self.record = self.dir / "argv.txt"

    def log(self, extra: str) -> Path:
        esc = lambda p: str(p).replace(" ", "\\ ")
        text = (
            "CompileSwift normal arm64 (in target 'x')\n    cd /\n    swiftc -c a.swift\n\n"
            f"Ld {esc(self.dir / 'other')} normal (in target 'other')\n    cd {esc(self.dir)}\n"
            f"    {esc(self.ld)} -o {esc(self.dir / 'other')}\n\n"
            f"Ld {esc(self.exe)} normal (in target 'cmux-next' from project 'cmux')\n    cd {esc(self.dir)}\n"
            f"    {esc(self.ld)} -Xlinker -reproducible{extra} -o {esc(self.exe)}\n\n"
        )
        path = self.dir / "reload.log"
        path.write_text(text)
        return path

    def run_relink(self, log, *more):
        env = dict(os.environ, RECORD=str(self.record))
        return subprocess.run([sys.executable, "-I", str(RELINK), str(log), str(self.exe), "/lists/new.txt", *more],
                              env=env, capture_output=True, text=True)

    def test_swaps_the_list_of_the_executables_link(self):
        res = self.run_relink(self.log(" -Xlinker -interposable_list -Xlinker /lists/old.txt"))
        self.assertEqual(res.returncode, 0, res.stderr)
        argv = self.record.read_text().split("\n")
        self.assertIn("/lists/new.txt", argv)
        self.assertNotIn("/lists/old.txt", argv)
        self.assertEqual(argv[argv.index("-o") + 1], str(self.exe))

    def test_adds_the_list_to_a_link_without_one(self):
        res = self.run_relink(self.log(""))
        self.assertEqual(res.returncode, 0, res.stderr)
        argv = self.record.read_text().split("\n")
        self.assertEqual(argv[argv.index("-interposable_list") + 2], "/lists/new.txt")

    def test_out_leaves_the_build_alone(self):
        out = self.dir / "elsewhere"
        res = self.run_relink(self.log(""), "--out", str(out))
        self.assertEqual(res.returncode, 0, res.stderr)
        argv = self.record.read_text().split("\n")
        self.assertEqual(argv[argv.index("-o") + 1], str(out))
        self.assertTrue(out.exists())

    def test_a_kept_copy_is_linked_from_the_builds_link(self):
        # build.sh's kept bundle: its executable is a copy, the log's Ld wrote the DerivedData one.
        log = self.log("")
        kept = self.dir / "kept" / "cmux DEV.app" / "Contents" / "MacOS"
        kept.mkdir(parents=True)
        env = dict(os.environ, RECORD=str(self.record))
        res = subprocess.run([sys.executable, "-I", str(RELINK), str(log), str(kept / "cmux DEV"), "/lists/new.txt"],
                             env=env, capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        argv = self.record.read_text().split("\n")
        self.assertEqual(argv[argv.index("-o") + 1], str(kept / "cmux DEV"))
        self.assertTrue((kept / "cmux DEV").exists())

    def test_no_link_for_the_executable_asks_for_a_build(self):
        path = self.dir / "empty.log"
        path.write_text("CompileSwift normal arm64\n    swiftc -c a.swift\n\n")
        self.assertEqual(self.run_relink(path).returncode, 2)


if __name__ == "__main__":
    unittest.main()
