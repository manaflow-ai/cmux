#!/usr/bin/env python3
"""A Swift-only push to a Debug slot switches it to the live code build once; later Swift-only pushes patch.

    python3 -m unittest scripts/cmux-next/tests/test_loop_swift_live.py

2026-12-10: every warm slot was set up with the default --build debug, and remote apply turned each swift-live push
into a full rebuild on a Debug slot, so no push patched Swift. A UI edit should show in a running DEV build in
seconds.
"""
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
spec = importlib.util.spec_from_file_location("cmux_loop_swift_live", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

VIEW = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/Checklist/WorkspaceTodoRow.swift"
OTHER = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/Checklist/WorkspaceTodoList.swift"


class DebugSlotGoesLive(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old_home = os.environ.get("HOME")
        os.environ["HOME"] = self.tmp.name
        self.p = loop.slot_paths("a")
        self.p["cache"].mkdir(parents=True)
        loop.save_state(self.p, {"slot": "a", "ready": True, "built_sha": "x", "sha": "x", "cores": 4,
                                 "build": "debug", "app": "/old.app", "last": {"ts": time.time()}})
        names = ("git", "changed_files", "sync_submodules", "resolve_daemons", "app_build", "remake_side",
                 "wait_healthy", "host_idle", "swift_patch")
        self.saved = {k: getattr(loop, k) for k in names}
        self.builds: list[str] = []
        self.patches: list[list[str]] = []
        self.changed = {("x", "y1"): [("M", VIEW)], ("x", "y2"): [("M", VIEW), ("M", OTHER)]}
        loop.git = lambda p, *a, check=True: ""
        loop.changed_files = lambda p, old, new: list(self.changed.get((old, new), []))
        loop.sync_submodules = lambda p: None
        loop.resolve_daemons = lambda p, state, **k: "release"

        def fake_build(p, state):
            self.builds.append(state.get("build"))
            return "/new.app"

        def fake_patch(p, state, files):
            self.patches.append(files)
            return {"ok": True, "detail": "patch.py: patch-1.dylib total_s=1.2"}

        loop.app_build = fake_build
        loop.remake_side = lambda *a, **k: None
        loop.wait_healthy = lambda *a, **k: {"ok": True}
        loop.host_idle = lambda state: False
        loop.swift_patch = fake_patch

    def tearDown(self):
        for k, v in self.saved.items():
            setattr(loop, k, v)
        if self.old_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.old_home
        self.tmp.cleanup()

    def apply(self, sha: str):
        args = loop.build_parser().parse_args(["remote", "apply", "--slot", "a", "--sha", sha, "--branch", "b",
                                                "--json"])
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = args.fn(args)
        return code, json.loads(buf.getvalue().strip().splitlines()[-1])

    def test_first_swift_push_switches_to_live_then_the_next_patches(self):
        code, out = self.apply("y1")
        self.assertEqual(code, 0, out)
        self.assertEqual(out["rung"], "rebuild")
        self.assertEqual(out["switched"], "live")
        self.assertEqual(self.builds, ["live"], "the switch builds the live code app")
        state = loop.load_state(self.p)
        self.assertEqual(state["build"], "live", "the slot keeps the live code build")
        self.assertEqual(state["built_sha"], "y1")
        # a later commit whose change since the build is live Swift only patches, no build
        self.changed[("y1", "y3")] = [("M", VIEW), ("M", OTHER)]
        code, out = self.apply("y3")
        self.assertEqual(code, 0, out)
        self.assertEqual(out["rung"], "swift-live")
        self.assertNotIn("switched", out)
        self.assertEqual(self.builds, ["live"], "no second build")
        self.assertEqual(self.patches, [sorted([VIEW, OTHER])])

    def test_a_live_slot_patches_a_push_at_another_commit(self):
        state = loop.load_state(self.p)
        state.update(build="live")
        loop.save_state(self.p, state)
        code, out = self.apply("y2")
        self.assertEqual(code, 0, out)
        self.assertEqual(out["rung"], "swift-live")
        self.assertEqual(self.builds, [])

    def test_a_failed_patch_still_rebuilds(self):
        state = loop.load_state(self.p)
        state.update(build="live")
        loop.save_state(self.p, state)
        loop.swift_patch = lambda p, state, files: {"ok": False, "why": "compile: error"}
        code, out = self.apply("y1")
        self.assertEqual(code, 0, out)
        self.assertEqual(out["rung"], "rebuild")
        self.assertEqual(self.builds, ["live"])


    def test_a_shown_push_logs_one_ui_reading_and_a_rebuild_none(self):
        ledger = Path(self.tmp.name) / "ui.jsonl"
        saved, loop.UI_LEDGER = loop.UI_LEDGER, ledger
        self.addCleanup(setattr, loop, "UI_LEDGER", saved)
        self.apply("y1")  # the switch to live: a rebuild, nothing logged
        self.assertFalse(ledger.exists())
        self.changed[("y1", "y3")] = [("M", VIEW)]
        code, out = self.apply("y3")
        self.assertEqual(out["rung"], "swift-live")
        rows = [json.loads(l) for l in ledger.read_text().splitlines()]
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["seconds"], round(out["total_s"], 3))
        self.assertIn("swift-live", rows[0]["source"])
        self.assertEqual(rows[0]["rung"], "swift-live")
        self.assertEqual(rows[0]["phases"], {k: v for k, v in out["phases"].items() if isinstance(v, (int, float))})


if __name__ == "__main__":
    unittest.main()
