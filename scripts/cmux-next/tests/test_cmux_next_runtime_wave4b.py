#!/usr/bin/env python3
"""Parity and mock-safety tests for scripts/cmux-next/ Wave 4B."""
from __future__ import annotations

import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]


def _load(name: str, rel: str):
    path = ROOT / rel
    if str(path.parent) not in sys.path:
        sys.path.insert(0, str(path.parent))
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class CmuxNextWave4BTests(unittest.TestCase):
    def test_classic_upgrade_nested_code_and_stable_procs(self):
        cu = _load("test_w4b_cu", "scripts/cmux-next/classic-upgrade-local-lab.py")
        with tempfile.TemporaryDirectory() as td:
            app = Path(td) / "cmux.app"
            (app / "Contents" / "_CodeSignature").mkdir(parents=True)
            (app / "Contents" / "_CodeSignature" / "CodeResources").write_bytes(b"\xcf\xfa\xed\xfe")
            (app / "Contents" / "MacOS").mkdir(parents=True)
            (app / "Contents" / "MacOS" / "cmux").write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 16)
            (app / "Contents" / "Resources" / "bin").mkdir(parents=True)
            (app / "Contents" / "Resources" / "bin" / "cmux-tui").write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 16)
            (app / "Contents" / "Resources" / "note.txt").write_text("hi", encoding="utf-8")
            (app / "Contents" / "Frameworks" / "Foo.framework").mkdir(parents=True)
            (app / "Contents" / "Helpers" / "Sub.app" / "Contents").mkdir(parents=True)

            fast = cu.nested_code_inside_out(app)
            orig_rglob = Path.rglob
            with mock.patch.object(Path, "rglob", autospec=True, side_effect=orig_rglob):
                slow = cu.nested_code_inside_out(app)
            self.assertEqual(sorted(fast), sorted(slow))
            self.assertEqual(len(fast), 3)

        fake = subprocess.CompletedProcess(
            ["ps"], 0, stdout="  4321 /Applications/cmux.app/Contents/MacOS/cmux\n  4322 /usr/bin/cmux-tui --headless --session cmux-app\n", stderr=""
        )
        with mock.patch.object(cu.subprocess, "run", return_value=fake) as mrun:
            procs = cu.find_running_stable_processes()
            self.assertEqual([p["pid"] for p in procs], [4321, 4322])
            mrun.assert_called_once()
        if sys.platform == "linux":
            self.assertIsInstance(cu.find_running_stable_processes(), list)

    def test_bench_launch_bundle_pids_and_mock_safety(self):
        bl = _load("test_w4b_bl", "scripts/cmux-next/bench_launch.py")
        fake = subprocess.CompletedProcess(
            ["ps"], 0, stdout="  7777 /tmp/Demo.app/Contents/MacOS/Demo\n  7778 /usr/bin/other\n", stderr=""
        )
        with mock.patch.object(bl.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(bl.bundle_pids("/tmp/Demo.app"), [7777])
            mrun.assert_called_once()
        if sys.platform == "linux":
            self.assertEqual(bl.bundle_pids("/nonexistent-bundle-xyz-4b"), [])

    def test_tab_switch_frames_keep_logs_parity(self):
        tsf = _load("test_w4b_tsf", "scripts/cmux-next/tab_switch_frames.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "src"
            (root / "logs").mkdir(parents=True)
            (root / "App.app" / "Contents").mkdir(parents=True)
            (root / "capture").mkdir(parents=True)
            (root / "logs" / "app.log").write_bytes(b"0123456789ABCDEF")
            (root / "logs" / "app.log.1").write_bytes(b"hello")
            (root / "App.app" / "Contents" / "skip.log").write_bytes(b"skip")
            (root / "capture" / "skip.log").write_bytes(b"skip")

            d1 = Path(td) / "d1"
            d2 = Path(td) / "d2"
            fast = sorted(tsf.keep_logs(str(root), str(d1), cap=8))
            orig_walk = os.walk
            with mock.patch.object(tsf.os, "walk", side_effect=orig_walk):
                slow = sorted(tsf.keep_logs(str(root), str(d2), cap=8))
            self.assertEqual(fast, slow)
            self.assertEqual(fast, ["logs/app.log", "logs/app.log.1"])
            self.assertEqual((d1 / "logs" / "app.log").read_bytes(), b"89ABCDEF")
            self.assertEqual((d1 / "logs" / "app.log").read_bytes(), (d2 / "logs" / "app.log").read_bytes())

    def test_media_tour_running_from_mock_safety(self):
        mt = _load("test_w4b_mt", "scripts/cmux-next/media/tour.py")
        sess = object.__new__(mt.Session)
        sess.prefix = []
        fake = subprocess.CompletedProcess(["pgrep"], 0, stdout="9001\n9002\n", stderr="")
        with mock.patch.object(mt.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(mt.running_from(sess, Path("/tmp/Demo.app")), [9001, 9002])
            mrun.assert_called_once()
        if sys.platform == "linux":
            self.assertEqual(mt.running_from(sess, Path("/nonexistent-tour-xyz-4b.app")), [])


if __name__ == "__main__":
    unittest.main()
