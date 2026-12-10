#!/usr/bin/env python3
"""A push whose change needs a clean build (Package.swift, the project, ...) builds it, never refuses.

    python3 -m unittest scripts/cmux-next/tests/test_loop_clean_push.py

2026-12-10: `loop push lane/composer-growth-frames-v2 --rebuild` on aws-m4pro-7 read
{"mode": "clean", "ok": false, "needs_clean": ["Packages/macOS/CmuxNext/Package.swift"]}: remote apply read
args.allow_clean, which no subcommand set, so a moved Package.swift wedged the slot. Leo (2026-12-06): "stop needing
this ceremony all the time".
"""
import argparse
import importlib.util
import io
import json
import os
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop_clean", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class CleanChangeBuilds(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.old_home = os.environ.get("HOME")
        os.environ["HOME"] = str(self.home)
        self.p = loop.slot_paths("a")
        self.p["cache"].mkdir(parents=True)
        loop.save_state(self.p, {"slot": "a", "ready": True, "built_sha": "x", "cores": 4, "build": "live",
                                 "app": "/old.app", "last": {"ts": time.time()}})
        names = ("git", "changed_files", "sync_submodules", "resolve_daemons", "app_build", "remake_side",
                 "wait_healthy", "host_idle", "swift_patch")
        self.saved = {k: getattr(loop, k) for k in names}
        self.builds: list[str] = []
        self.changed = [("M", "Packages/macOS/CmuxNext/Package.swift"), ("M", "Sources/App.swift")]
        loop.git = lambda p, *a, check=True: ""
        loop.changed_files = lambda p, old, new: list(self.changed)
        loop.sync_submodules = lambda p: None
        loop.resolve_daemons = lambda p, state: "release"

        def fake_build(p, state):
            self.builds.append("build")
            return "/new.app"

        loop.app_build = fake_build
        loop.remake_side = lambda *a, **k: None
        loop.wait_healthy = lambda *a, **k: {"ok": True}
        loop.host_idle = lambda state: False
        loop.swift_patch = lambda *a, **k: self.fail("a clean change is never live patched")

    def tearDown(self):
        for k, v in self.saved.items():
            setattr(loop, k, v)
        if self.old_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.old_home
        self.tmp.cleanup()

    def apply(self, *argv: str):
        """remote apply as `loop push` sends it, parsed by loop.py's own parser (no allow_clean in argv)."""
        args = loop.build_parser().parse_args(["remote", "apply", "--slot", "a", "--sha", "y", "--branch", "b",
                                                "--json", *argv])
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = args.fn(args)
        return code, json.loads(buf.getvalue().strip().splitlines()[-1])

    def test_push_rebuild_with_a_moved_package_swift_builds(self):
        code, out = self.apply("--rebuild")
        self.assertEqual(code, 0, out)
        self.assertTrue(out["ok"], out)
        self.assertNotIn("needs_clean", out)
        self.assertEqual(out["mode"], "clean")
        self.assertEqual(out["clean_files"], ["Packages/macOS/CmuxNext/Package.swift"])
        self.assertEqual(out["rung"], "rebuild")
        self.assertIn("build", out["phases"], "the build's seconds are logged")
        self.assertEqual(self.builds, ["build"])
        last = loop.load_state(self.p)["last"]
        self.assertEqual(last["mode"], "clean", "the slot history records the clean build")

    def test_plain_push_with_a_moved_package_swift_rebuilds_not_patches(self):
        code, out = self.apply()
        self.assertEqual(code, 0, out)
        self.assertEqual(out["rung"], "rebuild")
        self.assertEqual(out["mode"], "clean")
        self.assertEqual(self.builds, ["build"])

    def test_an_ordinary_change_keeps_its_mode(self):
        self.changed = [("M", "Sources/App.swift")]
        code, out = self.apply("--rebuild")
        self.assertEqual(code, 0, out)
        self.assertEqual(out["mode"], "incremental")
        self.assertNotIn("clean_files", out)


if __name__ == "__main__":
    unittest.main()
