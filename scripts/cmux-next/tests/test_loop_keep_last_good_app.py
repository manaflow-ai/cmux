#!/usr/bin/env python3
"""A failed keep-warm rebuild leaves the slot's last good app in place.

    python3 -m unittest scripts/cmux-next/tests/test_loop_keep_last_good_app.py

Leo, 2026-12-14: "wtf? fix this asap" (five warm DEV slots read `unhealthy`, "built app is gone", for 10 to 30 min).
scripts/reload.sh removes the tagged app when its build fails, so each failed rebuild cost the slot its app. RFD
0106/0265: the slot owns its build; nothing else's failure takes it.
"""
import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop_keep_last_good_app", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class KeepLastGoodApp(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.p = {"cache": root / "cache"}
        self.app = root / "Products" / "cmux DEV warm-a.app"
        (self.app / "Contents").mkdir(parents=True)
        (self.app / "Contents" / "marker").write_text("good")
        self.state = {"slot": "a", "build": "live", "app": str(self.app)}
        mock.patch.object(loop, "log").start()
        self.addCleanup(mock.patch.stopall)

    def test_failed_build_that_removes_the_app_gets_it_back(self):
        def reload_fails(p, state):  # what reload.sh's cleanup does on a failed build
            import shutil
            shutil.rmtree(self.app)
            raise RuntimeError("live code build failed")
        with mock.patch.object(loop, "live_build_run", side_effect=reload_fails):
            with self.assertRaises(RuntimeError):
                loop.live_build(self.p, self.state)
        self.assertEqual((self.app / "Contents" / "marker").read_text(), "good")
        self.assertIsNone(loop.product_missing({"ready": True, "app": str(self.app)}))

    def test_failed_build_that_kept_the_app_is_left_alone(self):
        with mock.patch.object(loop, "live_build_run", side_effect=RuntimeError("x")):
            with self.assertRaises(RuntimeError):
                loop.live_build(self.p, self.state)
        self.assertTrue(self.app.is_dir())

    def test_passed_build_drops_the_copy(self):
        with mock.patch.object(loop, "live_build_run", return_value=str(self.app)):
            self.assertEqual(loop.live_build(self.p, self.state), str(self.app))
        self.assertFalse((self.p["cache"] / loop.LAST_GOOD_DIR).exists())

    def test_app_lost_by_a_killed_build_comes_back_at_the_next_one(self):
        loop.keep_last_good_app(self.p, self.state)
        import shutil
        shutil.rmtree(self.app)  # the loop died mid-build; nothing restored it
        loop.keep_last_good_app(self.p, self.state)
        self.assertEqual((self.app / "Contents" / "marker").read_text(), "good")

    def test_slot_never_built_has_nothing_to_keep(self):
        loop.keep_last_good_app(self.p, {"slot": "a"})
        self.assertFalse((self.p["cache"] / loop.LAST_GOOD_DIR).exists())


if __name__ == "__main__":
    unittest.main()
