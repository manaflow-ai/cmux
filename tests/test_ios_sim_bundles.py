#!/usr/bin/env python3
"""scripts/ci/ios_sim_bundles.py: RFD 0051's per-bundle simsdk cutover. In shadow both sides run every bundle, as
before; with "on" the Mac runs only scripts/ci/ios-sim-mac-bundles.txt and the pool runs the rest, and the Mac
fallback runs the pool's share; the pool part works on the scripts/ci-only checkout of the kit-sim-pool jobs."""
from __future__ import annotations

import os
import subprocess
import sys
import shutil
import tempfile
import textwrap
import unittest
from pathlib import Path
import multiprocessing
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/ios_sim_bundles.py"
SKIPS = ["CmuxMobileInstantPerfTests", "CmuxMobileDesignCoreTests", "CmuxMobileRealtimeTests", "CmuxMobileTransportTests"]

PACKAGE = textwrap.dedent("""\
    let package = Package(targets: [
        .testTarget(name: "CmuxMobileAuthTests", dependencies: []),
        .testTarget(
            name: "CmuxMobileLiveTests",
            dependencies: []),
        .testTarget(name: "CmuxMobileShellTests"),
        .testTarget(name: "CmuxMobileInstantPerfTests"),
        .testTarget(name: "CmuxMobileDesignCoreTests"),
        .testTarget(name: "CmuxMobileRealtimeTests"),
        .testTarget(name: "CmuxMobileTransportTests"),
    ])
    #if os(Linux)
    package.targets = [.testTarget(name: "CmuxMobileLinkFFILinuxTests")]
    #endif
""")


class Bundles(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        (self.tmp / "Package.swift").write_text(PACKAGE)
        self.stays = self.tmp / "stays.txt"

    def run_part(self, part, mode, stays=(), package=True):
        self.stays.write_text("# comment\n" + "".join(f"{s}  # why\n" for s in stays))
        env = dict(os.environ, CMUX_IOS_SIM_MAC_BUNDLES=str(self.stays),
                   CMUX_IOS_SIM_BUNDLES=str(self.tmp / ("Package.swift" if package else "missing.swift")))
        if mode is None:
            env.pop("CMUX_IOS_SIM_LINUX", None)
        else:
            env["CMUX_IOS_SIM_LINUX"] = mode
        r = subprocess.run([sys.executable, "-I", str(SCRIPT), part], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        return r.returncode, r.stdout.split()

    def test_shadow_is_the_old_skips_on_every_side(self):
        for mode in (None, "", "shadow"):
            for part in ("mac", "fallback"):
                self.assertEqual(self.run_part(part, mode, ["CmuxMobileAuthTests"]), (0, [f"-skip-testing:{s}" for s in SKIPS]))
            rc, out = self.run_part("pool", mode, ["CmuxMobileAuthTests"])
            self.assertEqual((rc, out[1::2]), (0, [f"skip={s}" for s in SKIPS]))

    def test_on_splits_by_the_list(self):
        stays = ["CmuxMobileAuthTests"]
        self.assertEqual(self.run_part("mac", "on", stays), (0, ["-only-testing:CmuxMobileAuthTests"]))
        self.assertEqual(self.run_part("fallback", "on", stays),
                         (0, ["-only-testing:CmuxMobileLiveTests", "-only-testing:CmuxMobileShellTests"]))
        rc, out = self.run_part("pool", "on", stays)
        self.assertEqual(rc, 0)
        self.assertEqual(out[0::2], ["--arg"] * 5)
        self.assertEqual(out[1::2], [f"skip={s}" for s in SKIPS + stays])

    def test_on_with_every_bundle_listed_leaves_the_pool_nothing(self):
        stays = ["CmuxMobileAuthTests", "CmuxMobileLiveTests", "CmuxMobileShellTests"]
        self.assertEqual(self.run_part("pool", "on", stays), (3, []))
        self.assertEqual(self.run_part("fallback", "on", stays), (0, []))
        self.assertEqual(self.run_part("mac", "on", stays), (0, [f"-skip-testing:{s}" for s in SKIPS]))

    def test_on_with_an_empty_list_runs_nothing_on_the_mac(self):
        self.assertEqual(self.run_part("mac", "on", []), (0, []))
        self.assertEqual(self.run_part("fallback", "on", []), (0, [f"-skip-testing:{s}" for s in SKIPS]))

    def test_off_never_submits_the_pool(self):
        self.assertEqual(self.run_part("pool", "off"), (3, []))
        self.assertEqual(self.run_part("mac", "off"), (0, [f"-skip-testing:{s}" for s in SKIPS]))

    def test_a_linux_only_test_target_is_not_a_simulator_bundle(self):
        rc, _ = self.run_part("mac", "on", ["CmuxMobileLinkFFILinuxTests"])
        self.assertEqual(rc, 2)

    def test_an_unknown_bundle_in_the_list_fails(self):
        self.assertEqual(self.run_part("mac", "on", ["CmuxMobileNoSuchTests"])[0], 2)

    def test_the_pool_part_needs_no_package(self):
        rc, out = self.run_part("pool", "on", ["CmuxMobileAuthTests"], package=False)
        self.assertEqual((rc, out[1::2]), (0, [f"skip={s}" for s in SKIPS + ["CmuxMobileAuthTests"]]))
        self.assertEqual(self.run_part("mac", "on", package=False)[0], 2)

    def test_the_real_list_names_only_real_bundles(self):
        env = dict(os.environ, CMUX_IOS_SIM_LINUX="on")
        r = subprocess.run([sys.executable, "-I", str(SCRIPT), "mac"], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(r.returncode, 0, r.stderr)


class Wiring(unittest.TestCase):
    """Every simulator run reads its share from the script: no copy of the skips is left to drift."""

    def test_no_hand_copied_skips(self):
        for rel in (".github/workflows/cmux-next-ios-kit.yml", "scripts/ci/kit_sim_fleet.sh",
                    "scripts/ci/ios-kit-sim-mac-test.sh"):
            text = (ROOT / rel).read_text()
            self.assertNotIn("skip=CmuxMobile", text, rel)
            self.assertNotIn("-skip-testing:CmuxMobile", text, rel)

    def test_the_mac_steps_pass_their_part_and_the_mode(self):
        text = (ROOT / ".github/workflows/cmux-next-ios-kit.yml").read_text()
        self.assertIn("KIT_SIM_PART: mac", text)
        self.assertIn("KIT_SIM_PART: fallback", text)
        self.assertGreaterEqual(text.count("CMUX_IOS_SIM_LINUX: ${{ vars.CMUX_IOS_SIM_LINUX || 'shadow' }}"), 4)



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_IOS_SIM_BUNDLES_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
