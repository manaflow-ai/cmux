#!/usr/bin/env python3
"""The slot's xcodebuild shim is current on every build path, not only after `loop setup`.

    python3 -m unittest scripts/cmux-next/tests/test_loop_shim.py

A slot Mac (2026-12-09) kept a shim from before the move to one CAS per slot, still pointing at the per-Mac
shared store, and every push and lease there crashed Xcode's build service. A push now rewrites it before it builds.
"""
import argparse
import importlib.util
import io
import os
import subprocess
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

OLD_SHARED = "/Users/Shared/cmux-warm/cas"


class ShimRefreshedOnPush(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.old_home = os.environ.get("HOME")
        self.old_cas_env = os.environ.pop("LOOP_CAS", None)
        os.environ["HOME"] = str(self.home)
        self.p = loop.slot_paths("a")
        self.p["cache"].mkdir(parents=True)
        self.p["bin"].mkdir(parents=True)
        loop.save_state(self.p, {"slot": "a", "ready": True, "built_sha": "x", "cores": 4, "build": "debug",
                                 "last": {"ts": time.time()}})
        # The shim a setup before the per-slot CAS wrote: the Mac's one shared store.
        self.shim = self.p["bin"] / "xcodebuild"
        self.shim.write_text(f"#!/bin/bash\nreal=/usr/bin/xcodebuild\ncas={OLD_SHARED}\nexec \"$real\" \"$@\"\n")
        self.shim.chmod(0o755)
        names = ("CAS_ROOT", "run", "git", "changed_files", "sync_submodules", "resolve_daemons", "remake_side",
                 "wait_healthy", "host_idle", "run_marked")
        self.saved = {k: getattr(loop, k) for k in names}
        loop.CAS_ROOT = self.home / "cas"
        self.seen_at_build: list[str] = []

        def fake_run(argv, check=True, capture=True, env=None, cwd=None, timeout=None):
            argv = [str(a) for a in argv]
            if argv[:2] == ["xcrun", "--find"]:
                return subprocess.CompletedProcess(argv, 0, "/usr/bin/xcodebuild\n", "")
            if any(a.endswith("reload.sh") for a in argv):
                # The build itself: record which shim it would run (first on its PATH).
                first = Path(env["PATH"].split(":")[0]) / "xcodebuild"
                self.seen_at_build.append(first.read_text())
                return subprocess.CompletedProcess(argv, 1, "", "stop here")
            return subprocess.CompletedProcess(argv, 0, "", "")

        loop.run = fake_run
        # The build runs through run_marked (Popen, build.out timeline), not run(): record it the same way.
        loop.run_marked = lambda argv, out_path, cwd=None, env=None, timeout=None: (
            fake_run(argv, env=env, cwd=cwd, timeout=timeout), [])
        loop.git = lambda p, *a, check=True: ""
        loop.changed_files = lambda p, old, new: [("M", "Sources/App.swift")]
        loop.sync_submodules = lambda p: None
        loop.resolve_daemons = lambda p, state, **k: "release"  # #79933: overlap=CARGO_OVERLAP
        loop.remake_side = lambda *a, **k: None
        loop.wait_healthy = lambda *a, **k: {"ok": True}
        loop.host_idle = lambda state: False

    def tearDown(self):
        for k, v in self.saved.items():
            setattr(loop, k, v)
        if self.old_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.old_home
        if self.old_cas_env is not None:
            os.environ["LOOP_CAS"] = self.old_cas_env
        self.tmp.cleanup()

    def push(self):
        with redirect_stdout(io.StringIO()):
            return loop.remote_apply(argparse.Namespace(slot="a", sha="y", fetch=None, want_sha=None, branch="b",
                                                        rebuild=True, background=False, json=True,
                                                        allow_clean=True, lease=None, holder=None))

    def test_a_stale_shared_cas_shim_is_rewritten_before_the_build(self):
        self.push()
        self.assertEqual(len(self.seen_at_build), 1, "the push reached its build")
        built_with = self.seen_at_build[0]
        self.assertNotIn(OLD_SHARED, built_with)
        self.assertIn(f"cas={loop.CAS_ROOT / 'slot-a'}\n", built_with)
        self.assertIn('LOOP_JOBS:-4', built_with, "the slot's state cores")
        self.assertEqual(self.shim.read_text(), built_with)
        self.assertTrue(os.access(self.shim, os.X_OK))
        self.assertEqual(sorted(p.name for p in self.p["bin"].iterdir()), ["xcodebuild"], "no temp file left")

    def test_a_cached_build_compiles_one_swift_file_per_job(self):
        # Xcode 27.2 crashes replaying a cached batch job (cmux#77461); the slot's own CAS crashed the same way.
        script = self.p["checkout"] / "scripts/ci/fleet-compilation-cache.sh"
        script.parent.mkdir(parents=True)
        script.write_text("#!/bin/bash\necho SWIFT_ENABLE_PREFIX_MAPPING=YES\n")
        script.chmod(0o755)
        recorder = self.home / "real-xcodebuild"
        argv_out = self.home / "argv"
        recorder.write_text(f'#!/bin/bash\nprintf "%s\\n" "$@" > {argv_out}\n')
        recorder.chmod(0o755)
        self.push()
        shim = self.shim.read_text().replace("real=/usr/bin/xcodebuild", f"real={recorder}")
        self.shim.write_text(shim)
        subprocess.run([str(self.shim), "-scheme", "cmux", "build"], check=True)
        args = argv_out.read_text().splitlines()
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", args)
        self.assertIn("SWIFT_ENABLE_BATCH_MODE=$(CMUX_CI_SWIFT_BATCH_WHEN_CACHE_$(COMPILATION_CACHE_ENABLE_CACHING))",
                      args)
        self.assertIn("CMUX_CI_SWIFT_BATCH_WHEN_CACHE_YES=NO", args)
        self.assertIn("CMUX_CI_SWIFT_BATCH_WHEN_CACHE_NO=YES", args)

    def test_no_cache_keeps_batch_mode(self):
        os.environ["LOOP_CAS"] = "0"
        try:
            self.push()
        finally:
            os.environ.pop("LOOP_CAS", None)
        body = self.shim.read_text()
        self.assertIn("cas=''", body)  # the macros sit inside the cas-on branch only

    def test_a_current_shim_is_left_alone(self):
        self.push()
        mtime = self.shim.stat().st_mtime_ns
        os.utime(self.shim, ns=(mtime - 10**9, mtime - 10**9))
        self.push()
        self.assertEqual(self.shim.stat().st_mtime_ns, mtime - 10**9, "an identical shim is not rewritten")


class TheBuildsDerivedDataIsTheOneMapped(unittest.TestCase):
    """The shim maps the DerivedData a build passes (-derivedDataPath) to /^dd, not always the live seat: the debug
    seat's paths stayed absolute in its cache keys, so a seat at another path recompiled what the CAS held."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        self.old_home = os.environ.get("HOME")
        self.old_cas_env = os.environ.pop("LOOP_CAS", None)
        os.environ["HOME"] = str(self.home)
        self.p = loop.slot_paths("a")
        self.real = self.home / "real-xcodebuild"
        self.real.write_text('#!/bin/bash\nprintf "%s\\n" "$@"\n')
        self.real.chmod(0o755)
        script = self.p["checkout"] / "scripts/ci/fleet-compilation-cache.sh"
        script.parent.mkdir(parents=True)
        script.write_text('#!/bin/bash\necho "MAPPED_DD=$CMUX_FLEET_CAS_DERIVED_DATA"\n')
        script.chmod(0o755)
        self.saved = {k: getattr(loop, k) for k in ("CAS_ROOT", "run")}
        loop.CAS_ROOT = self.home / "cas"
        real = str(self.real)
        loop.run = lambda argv, **k: subprocess.CompletedProcess(argv, 0, real + "\n", "")

    def tearDown(self):
        for k, v in self.saved.items():
            setattr(loop, k, v)
        if self.old_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.old_home
        if self.old_cas_env is not None:
            os.environ["LOOP_CAS"] = self.old_cas_env
        self.tmp.cleanup()

    def mapped(self, *argv):
        loop.write_shim(self.p, 4)
        out = subprocess.run([str(self.p["bin"] / "xcodebuild"), *argv], capture_output=True, text=True, check=True)
        return [a for a in out.stdout.splitlines() if a.startswith("MAPPED_DD=")]

    def test_the_debug_seat_is_mapped_when_the_build_names_it(self):
        dd = str(self.p["dd_debug"])
        self.assertEqual(self.mapped("-scheme", "cmux", "-derivedDataPath", dd, "build"), [f"MAPPED_DD={dd}"])

    def test_a_build_naming_no_derived_data_maps_the_live_seat(self):
        self.assertEqual(self.mapped("-scheme", "cmux", "build"), [f"MAPPED_DD={self.p['dd']}"])


if __name__ == "__main__":
    unittest.main()
