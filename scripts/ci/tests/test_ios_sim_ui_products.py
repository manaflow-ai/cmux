#!/usr/bin/env python3
"""ui-build and test products=JOB of the simulator entrypoint, with tool doubles; no native build.

Build once, test on many hosts (Leo, 2026-11-27: "potentially the build/test dichotomy that xcode
sometimes have too"): `ui-build config=C` makes the UI tests' build-for-testing products and returns
them in evidence.zip; `test ui=... config=C products=JOB` runs them on another host. This checks the
routing (arguments, the one build-for-testing, the artifact's contents) on the Linux fleet:

    python3 scripts/ci/tests/test_ios_sim_ui_products.py
"""

import importlib.util
import json
import os
from pathlib import Path
import tarfile
import unittest
import zipfile
import multiprocessing
import sys
import threading
import time

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("release_build", HERE / "test_ios_sim_release_build.py")
release_build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release_build)

# The release-build doubles, plus build-for-testing products (an .xctestrun beside the apps) and
# BSD stat's `-f %z` (the size of a file).
TOOL = release_build.TOOL.replace(
    'elif name == "xcodebuild":\n    if args == ["-version"]:',
    '''elif name == "stat":
    assert args[:2] == ["-f", "%z"], args
    print(pathlib.Path(args[2]).stat().st_size)
elif name == "xcodebuild" and args[:1] == ["build-for-testing"]:
    if int(os.environ.get("FIXTURE_BUILD_FAILURE", "0")):
        print("error: fixture compile failure")
        sys.exit(65)
    config = args[args.index("-configuration") + 1]
    products = pathlib.Path(args[args.index("-derivedDataPath") + 1]) / "Build/Products"
    for app in ["CmuxMobileApp.app", "CmuxMobileAppUITests-Runner.app"]:
        (products / (config + "-iphonesimulator") / app).mkdir(parents=True, exist_ok=True)
        (products / (config + "-iphonesimulator") / app / "exe").write_text("fixture")
    (products / (config + "-iphonesimulator") / "CmuxMobileApp.app" / "Info.plist").write_bytes(b'<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.cmux.mobile.fixture</string></dict></plist>')
    (products / ("CmuxMobileApp_CmuxMobileApp_iphonesimulator26.0-arm64.xctestrun")).write_text("<plist/>")
elif name == "xcodebuild":
    if args == ["-version"]:''',
)

TOOL = TOOL.replace(
    'elif name == "unzip":',
    '''elif name == "unzip" and len(args) > 3 and args[2].endswith("products.zip"):
    with zipfile.ZipFile(args[2]) as z:
        z.extract(args[3], args[args.index("-d") + 1])
elif name == "unzip":''',
).replace(
    'elif name == "xcrun":',
    '''elif name == "xcrun" and args[:2] == ["simctl", "--set"]:
    command = args[3]
    if command == "create":
        print("fixture-udid")
    elif command == "install":
        # Stop at the install gate: the restored app must have reached it.
        print("fixture install failure", file=sys.stderr)
        sys.exit(67)
    elif command not in ("list", "boot", "bootstatus", "ui", "shutdown", "delete"):
        raise SystemExit("unexpected simulator operation: " + repr(args))
elif name == "xcrun":''',
)


class UIProductsTests(unittest.TestCase):
    run_script = release_build.ReleaseBuildTests.run_script
    calls = release_build.ReleaseBuildTests.calls

    def setUp(self):  # the release-build fixture, with the extended doubles
        release_build.ReleaseBuildTests.setUp(self)
        self.tool.write_text(TOOL)
        # The boot lock calls xcrun from Python, outside the shell functions
        # in BASH_ENV. Keep that subprocess on the same simulator double.
        xcrun = self.root / "xcrun"
        xcrun.write_text('#!/bin/bash\nfixture_tool xcrun "$@"\n')
        xcrun.chmod(0o755)
        self.env["PATH"] = f"{self.root}{os.pathsep}{self.env['PATH']}"
        self.env["COPYFILE_DISABLE"] = "1"  # keep macOS metadata out of the fixture archive
        self.bash_env.write_text(self.bash_env.read_text() + 'stat() { fixture_tool stat "$@"; }\n')

    def builds(self):
        return [c for c in self.calls() if c[0] == "xcodebuild" and c[1:] != ["-version"]
                and "-resolvePackageDependencies" not in c]

    def test_ui_build_builds_for_testing_once_and_returns_products(self):
        for config, configuration in [("demo", "Demo"), ("debug", "Debug")]:
            with self.subTest(config=config):
                trace = self.root / "calls.jsonl"
                if trace.exists():
                    trace.unlink()
                result = self.run_script("ui-build", f"config={config}")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                builds = self.builds()
                self.assertEqual(len(builds), 1, builds)
                command = builds[0]
                self.assertEqual(command[1], "build-for-testing")
                self.assertEqual(command[command.index("-configuration") + 1], configuration)
                self.assertEqual(command[command.index("-destination") + 1], "generic/platform=iOS Simulator")
                self.assertIn("CMUX_MOBILE_APPLE_SIGN_IN=YES", command)
                demo = "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG CMUX_MOBILE_DEMO"
                self.assertEqual(demo in command, configuration == "Demo")
                names = [c[0] for c in self.calls()]
                self.assertLess(names.index("ffi"), names.index("xcodegen"))
                self.assertNotIn("xcrun", names)  # no simulator, no runtime
                with zipfile.ZipFile(self.out / "evidence.zip") as archive:
                    self.assertIn("ui-products.tar.gz", archive.namelist())
                    info = json.loads(archive.read("ui-build.json"))
                    self.assertEqual(info["config"], configuration)
                    self.assertEqual(info["sha"], "a" * 40)
                    self.assertEqual(info["schema"], "cmux.ios-ui-build.v2")
                    self.assertEqual(info["xcode"], "Xcode fixture ")
                    self.assertEqual(info["xctestrun"], "CmuxMobileApp_CmuxMobileApp_iphonesimulator26.0-arm64.xctestrun")
                    self.assertGreater(info["bytes"], 0)
                with tarfile.open(self.out / "ui-products.tar.gz") as tar:
                    members = tar.getnames()
                self.assertIn("Products/CmuxMobileApp_CmuxMobileApp_iphonesimulator26.0-arm64.xctestrun", members)
                self.assertIn(f"Products/{configuration}-iphonesimulator/CmuxMobileAppUITests-Runner.app/exe", members)

    def test_ui_build_replaces_stale_test_descriptors(self):
        products = self.root / ".build/ios-sim-dd/dd-ui/Build/Products"
        products.mkdir(parents=True)
        (products / "old_iphonesimulator25.0-arm64.xctestrun").write_text("stale")
        result = self.run_script("ui-build", "config=debug")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        with tarfile.open(self.out / "ui-products.tar.gz") as tar:
            self.assertEqual([p for p in tar.getnames() if p.endswith(".xctestrun")],
                             ["Products/CmuxMobileApp_CmuxMobileApp_iphonesimulator26.0-arm64.xctestrun"])

    def product_fixture(self, **changes):
        result = self.run_script("ui-build", "config=debug")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        manifest = json.loads((self.out / "ui-build.json").read_text())
        manifest.update(changes)
        archive = self.root / "products.zip"
        with zipfile.ZipFile(archive, "w") as z:
            z.writestr("ui-build.json", json.dumps(manifest))
            z.write(self.out / "ui-products.tar.gz", "ui-products.tar.gz")
        (self.root / "calls.jsonl").unlink()
        return archive

    def test_restored_products_still_run_isolated_launch_install(self):
        archive = self.product_fixture()
        result = self.run_script("test", "ui=SomeUITests", "config=debug", "products=" + "a" * 24,
                                 CMUX_CI_UI_PRODUCTS=str(archive), CMUX_CI_SIM_CREATE="")
        self.assertEqual(result.returncode, 67, result.stdout + result.stderr)
        self.assertIn("fixture install failure", result.stderr)
        installs = [c for c in self.calls() if c[:3] == ["xcrun", "simctl", "--set"] and c[4] == "install"]
        self.assertEqual(len(installs), 1, self.calls())
        self.assertTrue(installs[0][-1].endswith("/ui-products/Products/Debug-iphonesimulator/CmuxMobileApp.app"))
        self.assertEqual(self.builds(), [])
        self.assertFalse(any(c[0] in ("ffi", "xcodegen", "cache") for c in self.calls()))

    def test_incompatible_product_manifest_refuses_before_unpack_or_install(self):
        archive = self.product_fixture(xcode="different Xcode build")
        result = self.run_script("test", "ui=SomeUITests", "config=debug", "products=" + "a" * 24,
                                 CMUX_CI_UI_PRODUCTS=str(archive), CMUX_CI_SIM_CREATE="")
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertIn("build identity mismatch", result.stderr)
        self.assertFalse(any("ui-products.tar.gz" in c for c in self.calls()))
        self.assertEqual(self.builds(), [])

    def test_ui_build_failure_fails_without_products(self):
        result = self.run_script("ui-build", "config=demo", FIXTURE_BUILD_FAILURE="65")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertFalse((self.out / "ui-products.tar.gz").exists())
        self.assertIn("fixture compile failure", (self.out / "ui-build.log").read_text())

    def test_ui_build_refuses_other_arguments_before_any_work(self):
        for args in [(), ("config=release",), ("config=demo", "ui=X"), ("ui=X",), ("config=demo", "device=iPhone,16e")]:
            with self.subTest(args=args):
                result = self.run_script("ui-build", *args)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertEqual(self.builds(), [])

    def test_products_refuses_what_would_build_here(self):
        job = "0" * 24
        cases = [
            (("ui=SomeUITests", f"products={job}"), "config="),
            (("ui=SomeUITests", "config=demo", f"products={job}", "only=CmuxMobileKitTests"), "without only="),
            (("ui=LaunchTTIColdUITests", "config=demo", f"products={job}"), "cold suites"),
            (("ui=SomeUITests", "config=demo", f"products={job}", "profile"), "profile"),
            (("ui=SomeUITests", "config=demo", f"products={job}", "duress=heavy"), "duress"),
            (("config=demo", f"products={job}"), "warm ui="),
            (("ui=SomeUITests", "config=demo", "products=xyz"), "24 hex"),
            (("ui=SomeUITests", "config=demo", f"products={job}"), "CMUX_CI_UI_PRODUCTS"),
        ]
        for args, message in cases:
            with self.subTest(args=args):
                result = self.run_script("test", *args)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn(message, result.stderr)
                self.assertEqual(self.builds(), [])

    def test_selection_names_a_real_target_and_suite_before_any_build(self):
        # dd16fd89 (2026-11-27): ui=CmuxMobileUITests/X (a target name, not a suite) built everything, ran the whole
        # UI target and matched no test; only=CmuxMobileKitTests/X names no kit test target. Both refuse first now.
        (self.root / "cmux-next-ios/UITests").mkdir(parents=True, exist_ok=True)
        (self.root / "cmux-next-ios/UITests/KeyRowUITests.swift").write_text("final class KeyRowUITests: XCTestCase {}\n")
        (self.root / "cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileWorkspacesTests").mkdir(parents=True, exist_ok=True)
        for args, message in [
            (("ui=CmuxMobileUITests/KeyRowUITests",), "no UI test suite class CmuxMobileUITests"),
            (("ui=KeyRowUITest",), "no UI test suite class KeyRowUITest"),
            (("only=CmuxMobileKitTests/ReturnHighlightTests",), "is not a CmuxMobileKit test target"),
        ]:
            with self.subTest(args=args):
                result = self.run_script("test", *args)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn(message, result.stderr)
                self.assertEqual(self.builds(), [])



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
    method_prio = {name: idx for idx, name in enumerate(())}
    work.sort(key=lambda item: (method_prio.get(item[1], 99), item[0], item[1]))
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
        and os.environ.get('TEST_IOS_SIM_UI_PRODUCTS_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
