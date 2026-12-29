#!/usr/bin/env python3
"""scripts/ci/ios_sim_runtime.py skips a runtime simctl lists as available whose files are not on disk.

2026-12-09, PagedList stress run 48321822344: a fleet host listed iOS 27.2 (24B8117) as available, its cryptex was
not mounted for the job user, and `simctl create` failed three times with "runtime path not found". The picker now
falls back to the next newest runtime whose bundlePath and runtimeRoot exist, and names the one it skipped.

Run: python3 scripts/ci/tests/test_ios_sim_runtime_paths.py
"""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HELPER = ROOT / "scripts/ci/ios_sim_runtime.py"


def runtime(version, build, root=None, phones=("iPhone 17 Pro", "iPhone 17")):
    r = {
        "identifier": f"com.apple.CoreSimulator.SimRuntime.iOS-{version.replace('.', '-')}",
        "buildversion": build,
        "version": version,
        "name": f"iOS {version}",
        "platform": "iOS",
        "isAvailable": True,
        "supportedDeviceTypes": [
            {"name": p, "identifier": "com.apple.CoreSimulator.SimDeviceType." + p.replace(" ", "-")} for p in phones
        ],
    }
    if root is not None:
        r["bundlePath"] = str(root / f"iOS {version}.simruntime")
        r["runtimeRoot"] = str(root / f"iOS {version}.simruntime/Contents/Resources/RuntimeRoot")
    return r


def run(listing, *args, declared="", path=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX_CI_IOS_SIM_RUNTIME")}
    if path:
        env["PATH"] = f"{path}{os.pathsep}{env.get('PATH', '')}"
    env["CMUX_CI_IOS_SIM_RUNTIME"] = declared
    return subprocess.run(
        [sys.executable, "-I", str(HELPER), *args],
        input=json.dumps(listing),
        capture_output=True,
        text=True,
        env=env,
    )


class SimulatorDeviceFamilies(unittest.TestCase):
    def test_review_ipads_use_project_device_families(self):
        # The app and its extensions must run in the same mode as the shipping targets
        # whether the step builds them, builds the UI tests or reuses test products.
        step = HELPER.with_name("cmux-next-ios-sim.sh").read_text()
        commands = "\n".join(line for line in step.splitlines() if not line.lstrip().startswith("#"))
        self.assertNotRegex(commands, r"\bTARGETED_DEVICE_FAMILY\s*=")


class MissingRuntimeFiles(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.present = base / "present"
        self.gone = base / "gone"  # never created: an unmounted cryptex
        for version in ("26.5",):
            (self.present / f"iOS {version}.simruntime/Contents/Resources/RuntimeRoot").mkdir(parents=True)

    def test_skips_newest_runtime_whose_bundle_is_gone(self):
        listing = {"runtimes": [runtime("27.2", "24B8117", self.gone), runtime("26.5", "23F77", self.present)]}
        out = run(listing, "--device", "iPhone,17,Pro", "--with-name")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertTrue(out.stdout.startswith("com.apple.CoreSimulator.SimRuntime.iOS-26-5 "), out.stdout)
        self.assertIn("skipping iOS 27.2 (24B8117)", out.stderr)
        self.assertIn("not on disk", out.stderr)

    def test_runtime_only_and_default_phone_skip_it_too(self):
        listing = {"runtimes": [runtime("27.2", "24B8117", self.gone), runtime("26.5", "23F77", self.present)]}
        self.assertEqual(run(listing, "--runtime-only").stdout.strip(), "com.apple.CoreSimulator.SimRuntime.iOS-26-5")
        self.assertTrue(run(listing).stdout.startswith("com.apple.CoreSimulator.SimRuntime.iOS-26-5 "))

    def test_present_newest_runtime_still_wins(self):
        (self.present / "iOS 27.2.simruntime/Contents/Resources/RuntimeRoot").mkdir(parents=True)
        listing = {"runtimes": [runtime("27.2", "24B8117", self.present), runtime("26.5", "23F77", self.present)]}
        out = run(listing, "--runtime-only")
        self.assertEqual(out.stdout.strip(), "com.apple.CoreSimulator.SimRuntime.iOS-27-2")
        self.assertNotIn("skipping", out.stderr)

    def test_listing_without_paths_is_believed(self):
        listing = {"runtimes": [runtime("27.2", "24B8117"), runtime("26.5", "23F77")]}
        self.assertEqual(run(listing, "--runtime-only").stdout.strip(), "com.apple.CoreSimulator.SimRuntime.iOS-27-2")

    def test_declared_build_with_files_gone_fails_and_says_why(self):
        listing = {"runtimes": [runtime("27.2", "24B8117", self.gone), runtime("26.5", "23F77", self.present)]}
        out = run(listing, "--runtime-only", declared="24B8117")
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("its files are not on disk", out.stderr)
        self.assertIn("iOS 26.5 (23F77)", out.stderr)

    def test_every_runtime_gone_fails_with_count(self):
        listing = {"runtimes": [runtime("27.2", "24B8117", self.gone)]}
        out = run(listing, "--runtime-only")
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("1 listed, none with its files on disk", out.stderr)


# An xcrun double: `simctl --set D create NAME TYPE RUNTIME` fails on the runtimes in REFUSE as CoreSimulator
# did on the SIP-enabled AWS Mac, and records every call.
XCRUN = """#!/bin/sh
echo "$*" >> "$PROBE_LOG"
case "$*" in
  *" create "*) for r in $REFUSE; do case "$*" in *"$r") printf '%s\\n' 'An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=401):' 'The iOS 27.2 simulator runtime is not available.' 'runtime path not found' >&2; exit 1;; esac; done; echo 0000-UDID;;
esac
exit 0
"""


class ProbeCreate(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.bin = Path(self.tmp.name) / "bin"
        self.bin.mkdir()
        (self.bin / "xcrun").write_text(XCRUN)
        (self.bin / "xcrun").chmod(0o755)
        self.log = Path(self.tmp.name) / "calls"
        self.listing = {"runtimes": [runtime("27.2", "24B8117"), runtime("26.5", "23F77")]}

    def probe(self, refuse, *args, declared=""):
        os.environ["PROBE_LOG"], os.environ["REFUSE"] = str(self.log), refuse
        try:
            return run(self.listing, "--device", "iPhone,17,Pro", "--with-name", "--probe", *args, declared=declared, path=self.bin)
        finally:
            del os.environ["PROBE_LOG"], os.environ["REFUSE"]

    def test_runtime_that_refuses_the_device_falls_back(self):
        out = self.probe("com.apple.CoreSimulator.SimRuntime.iOS-27-2")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertTrue(out.stdout.startswith("com.apple.CoreSimulator.SimRuntime.iOS-26-5 "), out.stdout)
        self.assertIn("skipping iOS 27.2 (24B8117): iPhone 17 Pro cannot be created on it here", out.stderr)
        self.assertIn("runtime path not found", out.stderr)
        calls = self.log.read_text()
        self.assertIn("delete all", calls)  # the probe device is not left behind

    def test_working_newest_runtime_is_kept(self):
        out = self.probe("none")
        self.assertTrue(out.stdout.startswith("com.apple.CoreSimulator.SimRuntime.iOS-27-2 "), out.stdout)
        self.assertNotIn("skipping", out.stderr)

    def test_every_runtime_refusing_fails_naming_them(self):
        out = self.probe("com.apple.CoreSimulator.SimRuntime.iOS-27-2 com.apple.CoreSimulator.SimRuntime.iOS-26-5")
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("refused by simctl create: iOS 27.2 (24B8117); iOS 26.5 (23F77)", out.stderr)

    def test_declared_build_that_refuses_fails(self):
        out = self.probe("com.apple.CoreSimulator.SimRuntime.iOS-27-2", declared="24B8117")
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("refused by simctl create: iOS 27.2 (24B8117)", out.stderr)

    def test_probe_needs_the_device_pick(self):
        out = run(self.listing, "--runtime-only", "--probe")
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("drop --runtime-only", out.stderr)


def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _run_parallel_main():
    import multiprocessing as mp  # noqa: PLC0415
    if (
        len(sys.argv) > 1
        or os.environ.get("TEST_IOS_SIM_RUNTIME_PATHS_SERIAL") == "1"
        or sys.platform == "win32"
        or "fork" not in mp.get_all_start_methods()
    ):
        return False
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, os.cpu_count() or 1, len(items))
    if workers <= 1:
        return False
    t0 = time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    sys.stderr.write(f"OK{suffix}\n")


    return True


if __name__ == "__main__":
    if not _run_parallel_main():
        unittest.main()
