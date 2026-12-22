#!/usr/bin/env python3
"""A side-instance make that died part way is remade over, not refused for good.

make created NAME's folders first and wrote its .side-instance marker last, so a make that failed in between (a re-seal
that did not verify, a look's timeout killing it) left a folder every later make refused: "hv-fleet exists and is not a
side instance" failed each look on that fleet Mac in 1 s (cmux#46348's proof record, 2026-11-29). make now writes a
state=making marker before its first step that can fail, and also remakes a marker-less folder that holds only its own
layout. A folder with anything else in it is still refused. Stand-ins for PlistBuddy, codesign and xattr: runs anywhere.
"""

from __future__ import annotations

import functools
import multiprocessing
import os
import plistlib
import shutil
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/side-instance.sh"
sys_path = str(Path(__file__).resolve().parent)
import sys  # noqa: E402

sys.path.insert(0, sys_path)
from test_side_instance_remake_clears_old_identity import BUDDY  # noqa: E402


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _run_cases_in_fork_pool(*classes: type[unittest.TestCase]) -> None:
    if sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    items = []
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name, val in vars(cls).items():
            if getattr(val, "_is_fork_case", False) and (cls.__name__, name) not in _FORK_RESULTS:
                items.append((cls.__name__, name))
    if len(items) < 2:
        return
    workers = min(len(items), _usable_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    try:
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        return
    try:
        results = pool.map(_run_fork_case, items)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class SideInstanceHalfMadeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        _run_cases_in_fork_pool(cls)

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = Path(tempfile.mkdtemp(prefix="side-instance-half-made-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for tool, body in {"PlistBuddy": BUDDY, "codesign": "#!/bin/sh\nexit 0\n", "xattr": "#!/bin/sh\nexit 0\n",
                           "defaults": "#!/bin/sh\nexit 0\n"}.items():
            self.tool(tool, body)
        self.env = {**os.environ, "HOME": str(self.tmp / "home"), "CMUX_SIDE_ROOT": str(self.tmp / "side"),
                    "SIDE_INSTANCE_PLISTBUDDY": str(self.bin / "PlistBuddy"), "PATH": f"{self.bin}:{os.environ['PATH']}"}
        self.dir = self.tmp / "side/hv-fleet"
        self.marker = self.dir / ".side-instance"
        self.from_app = self.tmp / "nightly.app"
        (self.from_app / "Contents/MacOS").mkdir(parents=True)
        with open(self.from_app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.nightly", "CFBundleExecutable": "cmux",
                           "CFBundleVersion": "1", "LSEnvironment": {"CMUX_TAG": "cmux-next"}}, f)

    def tool(self, name: str, body: str) -> None:
        (self.bin / name).write_text(body)
        (self.bin / name).chmod(0o755)

    def run_script(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(SCRIPT), *args], env=self.env, capture_output=True, text=True, timeout=60)

    def make(self) -> subprocess.CompletedProcess:
        return self.run_script("make", "hv-fleet", "--from", str(self.from_app))

    def marker_fields(self) -> dict:
        return dict(line.split("=", 1) for line in self.marker.read_text().splitlines())

    @_fork_case
    def test_a_make_that_fails_after_its_folders_is_remade(self):
        self.tool("codesign", "#!/bin/sh\nexit 1\n")  # the re-sealed copy does not verify
        failed = self.make()
        self.assertNotEqual(failed.returncode, 0, failed.stderr)
        self.assertEqual(self.marker_fields().get("state"), "making")
        listed = self.run_script("list")
        self.assertEqual(listed.returncode, 0, listed.stderr)
        self.assertIn("hv-fleet  (half made", listed.stdout)
        self.assertIn("half made", self.run_script("logs", "hv-fleet").stderr)

        self.tool("codesign", "#!/bin/sh\nexit 0\n")
        again = self.make()
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertNotIn("state", self.marker_fields())
        self.assertTrue(Path(self.marker_fields()["app"]).is_dir())

    @_fork_case
    def test_a_marker_less_folder_of_makes_own_layout_is_remade(self):
        # What an older make left when it died: its folders and a half-copied app, no marker.
        for sub in ("config/customize", "web-overlay", "web-slot", "cmux NEXT side.app/Contents"):
            (self.dir / sub).mkdir(parents=True)
        made = self.make()
        self.assertEqual(made.returncode, 0, made.stderr)
        self.assertIn("did not finish", made.stdout)
        self.assertTrue(Path(self.marker_fields()["app"]).is_dir())

    @_fork_case
    def test_a_folder_with_anything_else_is_moved_aside_not_deleted(self):
        # make moves a folder it did not write aside whole (never deletes it, never refuses: a leftover of another
        # tool costs a look nothing and loses nothing).
        (self.dir / "config").mkdir(parents=True)
        (self.dir / "notes.txt").write_text("someone's file")
        made = self.make()
        self.assertEqual(made.returncode, 0, made.stderr)
        self.assertIn("was not a side instance; moved aside", made.stdout)
        aside = [p for p in self.dir.parent.iterdir() if p.name.startswith(self.dir.name + ".stale-")]
        self.assertEqual(len(aside), 1, aside)
        self.assertEqual((aside[0] / "notes.txt").read_text(), "someone's file")
        self.assertTrue(Path(self.marker_fields()["app"]).is_dir())

    @_fork_case
    def test_remaking_over_a_half_made_remake_still_clears_the_replaced_identity(self):
        self.assertEqual(self.make().returncode, 0)
        first = self.marker_fields()
        self.tool("codesign", "#!/bin/sh\nexit 1\n")
        self.make()
        half = self.marker_fields()
        self.assertEqual((half["state"], half["bundle"], half["key"]), ("making", first["bundle"], first["key"]))


if __name__ == "__main__":
    unittest.main()
