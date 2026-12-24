#!/usr/bin/env python3
"""A warm slot's lease speed: priority, cargo unit retention, PR onto the base, side root on the app's volume.

    python3 -m unittest scripts/cmux-next/tests/test_loop_slot_speed.py
"""
import importlib.util
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class Priority(unittest.TestCase):
    def test_a_person_s_push_is_never_niced_and_keep_warm_only_niced(self):
        with patch.dict(os.environ, {}, clear=False):
            os.environ.pop("LOOP_BACKGROUND", None)
            self.assertEqual(loop.low_priority(["x"], {}), ["x"])
            os.environ["LOOP_BACKGROUND"] = "1"
            self.assertEqual(loop.low_priority(["x"], {}), ["nice", "-n", "10", "x"])


class LiveUnits(unittest.TestCase):
    def test_units_the_build_used_are_touched_and_others_left(self):
        with tempfile.TemporaryDirectory() as tmp:
            prof = Path(tmp)
            (prof / "deps").mkdir()
            used, stale = prof / "deps/libserde-0123456789abcdef.rlib", prof / "deps/libold-fedcba9876543210.rlib"
            for f in (used, stale):
                f.write_text("x")
                os.utime(f, (1, 1))
            msg = json.dumps({"reason": "compiler-artifact", "fresh": True, "filenames": [str(used)]})
            self.assertEqual(loop.touch_live_units(prof, msg + "\nnot json\n"), 1)
            # The mark is the access time: a dependency whose modification time moved made cargo rerun every
            # build script above it on every build (#83846).
            self.assertGreater(used.stat().st_atime, 1)
            self.assertEqual(used.stat().st_mtime, 1)
            self.assertEqual((stale.stat().st_atime, stale.stat().st_mtime), (1, 1))


class OntoBase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        self.git("init", "-q", "-b", "feat-cmux-next")
        self.git("config", "user.email", "t@t")
        self.git("config", "user.name", "t")
        self.c1 = self.commit("a", "1")
        self.git("checkout", "-qb", "pr")
        self.pr = self.commit("b", "pr")
        self.git("checkout", "-q", "feat-cmux-next")
        self.tip = self.commit("c", "tip")
        self.git("update-ref", "refs/remotes/origin/feat-cmux-next", self.tip)

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *a):
        return subprocess.run(["git", "-C", str(self.repo), *a], check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, name, text):
        (self.repo / name).write_text(text + "\n")
        self.git("add", ".")
        self.git("commit", "-qm", name)
        return self.git("rev-parse", "HEAD")

    def test_a_clean_pr_builds_merged_onto_the_slot_base(self):
        out = {}
        merged = loop.onto_base({"checkout": self.repo}, {"built_sha": self.tip}, self.pr, out)
        self.assertEqual(self.git("rev-parse", f"{merged}^1"), self.tip)
        self.assertEqual(self.git("rev-parse", f"{merged}^2"), self.pr)
        self.assertEqual(out["pr_head"], self.pr)
        self.assertEqual(loop.onto_base({"checkout": self.repo}, {"built_sha": self.tip}, merged, {}), merged)

    def test_a_conflict_or_the_opt_out_builds_the_bare_head(self):
        self.git("checkout", "-qb", "pr2", self.c1)
        pr2 = self.commit("c", "other")
        out = {}
        self.assertEqual(loop.onto_base({"checkout": self.repo}, {"built_sha": self.tip}, pr2, out), pr2)
        self.assertIn("conflicts", out["onto_base"])
        with patch.dict(os.environ, {"LOOP_PR_ONTO_BASE": "0"}):
            self.assertEqual(loop.onto_base({"checkout": self.repo}, {"built_sha": self.tip}, self.pr, {}), self.pr)


class SideRoot(unittest.TestCase):
    def test_one_volume_keeps_the_default_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertIsNone(loop.side_root({"cache": Path(tmp)}))

    def test_another_volume_puts_the_root_beside_the_app(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(loop, "volume_of", side_effect=[1, 2]), \
                patch.dict(os.environ, {}, clear=False):
            os.environ.pop("CMUX_SIDE_ROOT", None)
            os.environ.pop("LOOP_SIDE_ROOT", None)
            root = loop.side_root({"cache": Path(tmp)})
            self.assertEqual(root, Path(tmp).resolve() / "side-root")
            self.assertTrue(root.is_dir())


if __name__ == "__main__":
    unittest.main()
