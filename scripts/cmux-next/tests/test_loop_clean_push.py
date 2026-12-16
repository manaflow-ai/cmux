#!/usr/bin/env python3
"""A push whose change needs a project rebuild (Package.swift, the project, ...) stays incremental.

    python3 -m unittest scripts/cmux-next/tests/test_loop_clean_push.py

2026-12-10: `loop push BRANCH --rebuild` on a fleet slot used to label a warm project rebuild as a full/clean build.
The slot already reuses its DerivedData, so the result must describe the rebuild as incremental.
"""
import argparse
import importlib.util
import io
import json
import os
import tempfile
import time
import unittest
from unittest import mock
from contextlib import redirect_stdout
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop_clean", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class ProjectChangeBuildsIncrementally(unittest.TestCase):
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
        self.saved["require_disk_room"] = loop.require_disk_room
        self.builds: list[str] = []
        self.changed = [("M", "Packages/macOS/CmuxNext/Package.swift"), ("M", "Sources/App.swift")]
        loop.git = lambda p, *a, check=True: ""
        loop.changed_files = lambda p, old, new: list(self.changed)
        loop.sync_submodules = lambda p: None
        loop.resolve_daemons = lambda p, state, **k: "release"

        def fake_build(p, state):
            self.builds.append("build")
            return "/new.app"

        loop.app_build = fake_build
        loop.remake_side = lambda *a, **k: None
        loop.wait_healthy = lambda *a, **k: {"ok": True}
        loop.host_idle = lambda state: False
        loop.swift_patch = lambda *a, **k: self.fail("a clean change is never live patched")
        loop.require_disk_room = lambda p, state, phases, owner: {"free_gb": 100.0, "floor_gb": loop.DISK_FLOOR_GB,
                                                                   "low": False, "trimmed": []}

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
        self.assertEqual(out["mode"], "incremental")
        self.assertEqual(out["project_files"], ["Packages/macOS/CmuxNext/Package.swift"])
        self.assertEqual(out["rung"], "rebuild")
        self.assertIn("build", out["phases"], "the build's seconds are logged")
        self.assertEqual(self.builds, ["build"])
        last = loop.load_state(self.p)["last"]
        self.assertEqual(last["mode"], "incremental", "the slot history records the warm rebuild")

    def test_plain_push_with_a_moved_package_swift_rebuilds_not_patches(self):
        code, out = self.apply()
        self.assertEqual(code, 0, out)
        self.assertEqual(out["rung"], "rebuild")
        self.assertEqual(out["mode"], "incremental")
        self.assertEqual(self.builds, ["build"])

    def test_an_ordinary_change_keeps_its_mode(self):
        self.changed = [("M", "Sources/App.swift")]
        code, out = self.apply("--rebuild")
        self.assertEqual(code, 0, out)
        self.assertEqual(out["mode"], "incremental")
        self.assertNotIn("clean_files", out)

    def test_no_build_push_does_not_run_disk_admission(self):
        self.changed = [("M", "docs/a.md")]
        loop.start_stopped = lambda p, state, phases: None
        admission = mock.Mock()
        saved = loop.require_disk_room
        loop.require_disk_room = admission
        try:
            code, out = self.apply()
        finally:
            loop.require_disk_room = saved
        self.assertEqual(code, 0, out)
        self.assertEqual(out["rung"], "none")
        admission.assert_not_called()


if __name__ == "__main__":
    unittest.main()
