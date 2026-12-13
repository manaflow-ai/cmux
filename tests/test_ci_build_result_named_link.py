"""scripts/ci/build_result.py pack stores a named symlink into the root as its target's contents.

cargo makes release/<bin>.dSYM a link to deps/<bin>-<hash>.dSYM. pack refused every symlink, so every macOS leg's
pack failed (cmux run 49098429344: "acpmux-standalone.dSYM is a symlink") and no Mac leg ever stored a result.
A named link into the root now round-trips as real files; a named link out of the root, and links inside a stored
directory, are still refused.
"""
from __future__ import annotations

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/build_result.py"
SPEC = importlib.util.spec_from_file_location("build_result_named_link", SCRIPT)
build_result = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = build_result
SPEC.loader.exec_module(build_result)

ENV = {"BUILD_RESULT_COMMIT": "a" * 40}


class NamedLink(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.src, self.store, self.dest = base / "src", base / "store", base / "dest"
        self.src.mkdir()
        self.dest.mkdir()
        (self.src / "dist").mkdir()
        (self.src / "dist" / "bin").write_text("bin\n")

    def test_a_named_link_into_the_root_is_stored_as_its_target(self):
        deps = self.src / "deps" / "bin-1234.dSYM" / "Contents"
        deps.mkdir(parents=True)
        (deps / "Info.plist").write_text("plist\n")
        (self.src / "bin.dSYM").symlink_to(self.src / "deps" / "bin-1234.dSYM")
        build_result.pack(self.store, "k", ["dist", "bin.dSYM"], self.src, ENV)
        hit, line, _ = build_result.unpack(self.store, "k", self.dest)
        self.assertTrue(hit, line)
        self.assertFalse((self.dest / "bin.dSYM").is_symlink())
        self.assertEqual((self.dest / "bin.dSYM" / "Contents" / "Info.plist").read_text(), "plist\n")

    def test_a_named_link_out_of_the_root_is_refused(self):
        outside = Path(self.tmp.name) / "outside"
        outside.mkdir()
        (outside / "f").write_text("x")
        (self.src / "out.dSYM").symlink_to(outside)
        with self.assertRaises(ValueError):
            build_result.pack(self.store, "k", ["out.dSYM"], self.src, ENV)

    def test_a_link_inside_a_stored_directory_is_refused(self):
        (self.src / "dist" / "link").symlink_to(self.src / "dist" / "bin")
        with self.assertRaises(ValueError):
            build_result.pack(self.store, "k", ["dist"], self.src, ENV)


if __name__ == "__main__":
    unittest.main()
