#!/usr/bin/env python3
"""A gate plans, and a suite step accepts, only suites the build compiles (scripts/ci/swift_static_suites.py).

On 2026-12-03 the omnibar revert gate (f1e8bb3a) planned `--filter AddMachineShotsTests` (an enum of shot
helpers with no test) and `--filter BlockingCheckCostTests` (inside `#if CMUX_BLOCKING_CHECKS && !DEBUG`).
package-test-lane.sh `suite` built CmuxNext for 13 minutes, then `swift test list` had no such test and the
shard failed, twice for each of two shards. These checks hold the planner and the step to the build's view:
the planner drops such names, and the step refuses one in seconds, before its build.
"""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import textwrap
import unittest
import os
import multiprocessing
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import swift_static_suites as sss  # noqa: E402

spec = importlib.util.spec_from_file_location("gate_plan", ROOT / "scripts" / "cmux-next" / "gate-plan.py")
gate_plan = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate_plan)

CMUXNEXT = ROOT / "Packages" / "macOS" / "CmuxNext"


import functools as _functools


@_functools.lru_cache(maxsize=1)
def _cached_graph():
    return gate_plan.route_mod.load_graph(ROOT)


@_functools.lru_cache(maxsize=None)
def _every_suite_tuple(target: str) -> tuple[str, ...]:
    return tuple(gate_plan.suite_filters(_cached_graph(), target, [], every=True)[0])


def every_suite(target: str) -> list[str]:
    return list(_every_suite_tuple(target))


class PlannerEmitsOnlyCompiledSuites(unittest.TestCase):
    def test_a_helper_enum_named_tests_is_no_filter(self):
        # AddMachineShotsTests is `@MainActor enum` with a static render helper and no test.
        self.assertTrue((CMUXNEXT / "Tests/CmuxNextAppTests/AddMachineShotsTests.swift").is_file())
        self.assertNotIn("AddMachineShotsTests", every_suite("CmuxNextAppTests"))

    def test_a_suite_the_debug_build_leaves_out_is_no_filter(self):
        source = (CMUXNEXT / "Tests/CmuxNextCompatTests/BlockingCheckCostTests.swift").read_text()
        self.assertIn("#if CMUX_BLOCKING_CHECKS && !DEBUG", source)
        self.assertNotIn("BlockingCheckCostTests", every_suite("CmuxNextCompatTests"))

    def test_ordinary_suites_stay(self):
        app = every_suite("CmuxNextAppTests")
        self.assertGreater(len(app), 1000)
        # A suite declared in one file whose tests are in an extension in another file stays too.
        self.assertIn("ThemeFileSaveTests", every_suite("CmuxNextAppTests") + every_suite("CmuxNextDesignTests")
                      + every_suite("CmuxNextSettingsTests"))


class Scanner(unittest.TestCase):
    def test_files_without_either_marker_skip_the_regex(self):
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            path = pkg / "Helper.swift"
            path.write_text("struct Helper { func render() {} }\n")
            with mock.patch.object(sss, "TEST_MARK", wraps=sss.TEST_MARK) as pattern:
                self.assertEqual(sss.suites(pkg), {})
                self.assertEqual(sss.runnable(["Helper"], [path], set()), ([], ["Helper"]))
                pattern.search.assert_not_called()

    def test_both_marker_spellings_reach_the_scanner(self):
        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            paths = [pkg / f"{name}.swift" for name in ("Modern", "Classic", "Helper")]
            paths[0].write_text("extension Modern { @Test func works() {} }")
            paths[1].write_text("class Classic: XCTestCase { func\n  testIt() {} }")
            paths[2].write_text("struct Helper { static func testOnly() {} } // @Test")
            self.assertEqual(set(sss.suites(pkg)), {"Modern", "Classic"})
            self.assertEqual(sss.runnable(["Classic", "Helper", "Modern"], paths, set()),
                             (["Classic", "Modern"], ["Helper"]))

    def test_method_modifiers_and_word_boundaries(self):
        source = "static func testA() {} class func testB() {} nonfunc testC() {} func testD() {}"
        self.assertEqual(sss.TEST_MARK.findall(source), ["func testD()"])
        self.assertEqual(self.holding("class Suite { " + source + " }"), {"Suite"})
        self.assertEqual(self.holding("class Helper { class func testX() {} }"), set())

    def holding(self, code: str, defines=frozenset()) -> set[str]:
        return sss.scan(textwrap.dedent(code), set(defines))[1]

    def test_conditions(self):
        code = """
            #if DEBUG
            struct InDebugTests { @Test func a() {} }
            #else
            struct InReleaseOnlyTests { @Test func a() {} }
            #endif
            #if FLAG_NOBODY_SETS
            struct FlagTests { @Test func a() {} }
            #elseif canImport(AppKit) && os(macOS)
            struct ElseifTests { @Test func a() {} }
            #endif
            #if (DEBUG || CMUX_BLOCKING_CHECKS) && canImport(Darwin) // the detector is Darwin-only
            struct CommentedTests { @Test func a() {} }
            #endif
            #if os(Linux)
            struct LinuxTests { @Test func a() {} }
            #endif
            """
        self.assertEqual(self.holding(code), {"InDebugTests", "ElseifTests", "CommentedTests"})
        self.assertIn("FlagTests", self.holding(code, {"FLAG_NOBODY_SETS"}))

    def test_helpers_strings_comments_and_nesting(self):
        code = """
            enum HelperTests { static func render() -> Int { 1 }; static func testable() {} }
            // struct CommentedOutTests { @Test func a() {} }
            let text = "struct InAStringTests { @Test func a() {} }"
            struct Outer {
                struct InnerTests { @Test("opens { a window") func a() {} }
            }
            final class LegacyTests: XCTestCase { func testIt() {} }
            """
        self.assertEqual(self.holding(code), {"Outer", "InnerTests", "LegacyTests"})

    def test_ordinary_source_skips_character_by_character_token_probes(self):
        class CountedText(str):
            probes = 0

            def startswith(self, *args, **kwargs):
                self.probes += 1
                return super().startswith(*args, **kwargs)

        ordinary = "let ratio = numerator / denominator; struct Source {}\n" * 1000
        text = CountedText(ordinary + "// ignored\n")
        self.assertEqual(sss.blank_comments_and_strings(text), ordinary + " " * 10 + "\n")
        # Two ordinary-source startswith probes per byte before the skip.
        self.assertLess(text.probes, 20)

    def test_comment_and_string_boundaries_preserve_lines_and_suites(self):
        code = textwrap.dedent(r'''
            let ratio = 4 / 2
            // struct HiddenLine { @Test func a() {} }
            /* struct HiddenBlock { @Test func a() {} }
               second line */
            let ordinary = "struct HiddenEscaped { @Test func a() {} } \" text"
            let raw = #"struct HiddenRaw { @Test func a() {} }"#
            let multiline = """
                struct HiddenMultiline { @Test func a() {} }
            """
            struct RealTests { @Test func a() {} }
            #if NEVER
            struct HiddenConditional { @Test func a() {} }
            #endif
        ''')
        masked = sss.blank_comments_and_strings(code)
        self.assertEqual(len(masked), len(code))
        self.assertEqual([i for i, ch in enumerate(masked) if ch == "\n"],
                         [i for i, ch in enumerate(code) if ch == "\n"])
        for name in ("Line", "Block", "Escaped", "Raw", "Multiline"):
            self.assertNotIn("Hidden" + name, masked)
        self.assertEqual(sss.scan(code, set())[1], {"RealTests"})

    def test_unreadable_condition_counts_as_compiled(self):
        self.assertTrue(sss.condition_holds("SOMETHING >= 3", set()))

    def test_blank_comments_and_strings_edge_cases(self):
        cases = (
            'let a = ""',
            'let a = #""#',
            'let a = "\n" // tail',
            'let a = "unterminated\nstruct RealTests { @Test func a() {} }"',
            'let a = "esc\\" + "ok"',
            'let a = """a\\"""b"""',
            'let a = ##"raw\nnext"##',
            'let a = "a\\\n\nb"',
            '/* unterminated block\nstruct Hidden { @Test func a() {} }',
        )
        for text in cases:
            masked = sss.blank_comments_and_strings(text)
            self.assertEqual(len(masked), len(text), text)
            self.assertEqual(
                [idx for idx, ch in enumerate(masked) if ch == "\n"],
                [idx for idx, ch in enumerate(text) if ch == "\n"],
                text,
            )
        self.assertEqual(
            sss.scan('let a = "unterminated\nstruct RealTests { @Test func a() {} }"', set())[1],
            {"RealTests"},
        )

    def test_suites_parallel_matches_serial_on_many_files(self):
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")
            tdir = pkg / "Tests" / "BigTests"
            tdir.mkdir(parents=True)
            for idx in range(72):
                body = (
                    f"struct Suite{idx}Tests {{ @Test func a() {{}} }}\n"
                    if idx % 3 == 0
                    else f"struct Helper{idx} {{ func render() {{}} }}\n"
                )
                (tdir / f"File{idx}.swift").write_text(body, encoding="utf-8")
            with mock.patch.dict(os.environ, {"SWIFT_STATIC_SUITES_SERIAL": "1"}):
                serial = sss.suites(pkg)
            with mock.patch.dict(os.environ, {"SWIFT_STATIC_SUITES_SERIAL": "0"}):
                parallel = sss.suites(pkg)
            self.assertEqual(parallel, serial)
            self.assertEqual(len(parallel), 24)


class StepRefusesBeforeItsBuild(unittest.TestCase):
    def run_check(self, *filters: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, str(ROOT / "scripts/ci/swift_static_suites.py"), "check",
                               str(CMUXNEXT), *filters], capture_output=True, text=True, timeout=120)

    def test_the_two_omnibar_gate_filters_are_refused(self):
        done = self.run_check("ActionCatalogTests,AddMachineShotsTests", "BlockingCheckCostTests")
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertIn("AddMachineShotsTests", done.stderr)
        self.assertIn("BlockingCheckCostTests", done.stderr)
        self.assertNotIn("ActionCatalogTests in", done.stderr)

    def test_compiled_suites_and_patterns_pass(self):
        done = self.run_check("ActionCatalogTests", "CmuxNextBrowserTests.BrowserChromeSharedEdgeTests", "each:Sidebar",
                              "HostPressure")
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_lane_runs_the_check_before_the_build(self):
        lane = (ROOT / "scripts/ci/package-test-lane.sh").read_text()
        check = lane.index("swift_static_suites.py check")
        build = lane.index('echo "::group::swift build --build-tests ${configuration[*]} $suite_package"')
        web = lane.index("ensure_web_bundles ;;")
        self.assertLess(check, web, "the check runs before the web bundles and the build")
        self.assertLess(check, build)

    def test_tmp_package(self):
        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            (pkg / "Package.swift").write_text('let s: [SwiftSetting] = [.define("ON"), .define("REL", .when(configuration: .release))]\n')
            (pkg / "Tests" / "T").mkdir(parents=True)
            (pkg / "Tests" / "T" / "A.swift").write_text(
                "#if ON\nstruct OnTests { @Test func a() {} }\n#endif\n#if REL\nstruct RelTests { @Test func a() {} }\n#endif\n")
            self.assertEqual(set(sss.suites(pkg, "debug")), {"OnTests"})
            self.assertEqual(set(sss.suites(pkg, "release")), {"OnTests", "RelTests"})


class PackageDiscovery(unittest.TestCase):
    def test_a_suite_that_moved_to_another_target_is_an_error_with_its_new_name(self):
        # cmux#88699 moved TooltipHoverIntentTests from CmuxNextAppTests to CmuxNextMobileHostTests (2026-12-25). The old
        # Target.Suite passed this check, and the lane built for minutes before no test matched.
        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n")
            for target, body in (("AppTests", "struct StaysTests { @Test func a() {} }"),
                                 ("HostTests", "struct MovedTests { @Test func a() {}\n struct InnerTests { @Test func b() {} } }")):
                (pkg / "Tests" / target).mkdir(parents=True)
                (pkg / "Tests" / target / "x.swift").write_text(body + "\n")

            def check(*args):
                return subprocess.run([sys.executable, str(ROOT / "scripts/ci/swift_static_suites.py"), "check", str(pkg), *args],
                                      capture_output=True, text=True)
            for good in ("MovedTests", "HostTests.MovedTests", "MovedTests.InnerTests", "HostTests.MovedTests.InnerTests", "AppTests"):
                self.assertEqual(check(good).returncode, 0, good)
            for mode in ((), ("--sort",)):
                r = check("AppTests.MovedTests", "StaysTests", *mode)
                self.assertEqual(r.returncode, 1, mode)
                self.assertIn("AppTests.MovedTests", r.stderr)
                self.assertIn("HostTests.MovedTests now", r.stderr)
                self.assertNotIn("gone", r.stdout)
            r = check("BaseOnlyTests", "StaysTests", "--sort")  # a suite only the base has: listed, no error
            self.assertEqual((r.returncode, r.stdout), (0, "gone BaseOnlyTests\nkept StaysTests\n"))

    def test_excluded_trees_are_pruned_before_enumeration(self):
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as raw:
            pkg = Path(raw)
            expected = ["Package.swift", "Tests/T/B.swift", "Tests/T/.swiftpm-other/C.swift",
                        "Tests/T/Directory.swift", "Tests/T/link.swift"]
            for name in ("Package.swift", "Tests/T/B.swift", "Tests/T/.swiftpm-other/C.swift",
                         ".build/checkouts/Hidden.swift", "Tests/T/.build-release/Hidden.swift",
                         "Tests/T/.swiftpm/cache/Hidden.swift", "Tests/T/.build-ignore.swift"):
                path = pkg / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("struct T {}")
            (pkg / "Tests/T/Directory.swift").mkdir()
            (pkg / "Tests/T/link.swift").symlink_to(pkg / ".build", target_is_directory=True)
            seen = []
            real = os.scandir

            def observe(path):
                seen.append(Path(path).relative_to(pkg).parts)
                return real(path)

            with mock.patch("os.scandir", side_effect=observe):
                result = sss.package_files(pkg)
            self.assertEqual(result, sorted(pkg / name for name in expected))
            self.assertFalse(any(any(part.startswith(".build") or part == ".swiftpm" for part in parts)
                                 for parts in seen), seen)
            self.assertFalse(any("link.swift" in parts for parts in seen), seen)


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
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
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


def _run_parallel_main(priority_classes=(), serial_methods=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    all_work = []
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
                all_work.append((obj.__name__, method))
    serial_set = set(serial_methods)
    unknown = serial_set - set(all_work)
    if unknown:
        raise ValueError(f"unknown serial_methods: {sorted(unknown)}")
    work = [item for item in all_work if item not in serial_set]
    serial_work = sorted(item for item in all_work if item in serial_set)
    prio = set(priority_classes)
    work.sort(key=lambda item: (0 if item[0] in prio else 1, item[0], item[1]))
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

    # Pre-warm the CmuxNext module graph once in the parent so fork workers share it via COW.
    _cached_graph()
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

    for item in serial_work:
        ran, fails, errs, sk, xf, xp = _run_one_parallel_test(item)
        total_run += ran
        all_failures.extend(fails)
        all_errors.extend(errs)
        total_skipped += sk
        total_xfail += xf
        total_xpass += xp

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


class TargetResolution(unittest.TestCase):
    def make_pkg(self, tmp: Path) -> Path:
        pkg = tmp / "Pkg"
        (pkg / "Tests" / "TargetATests").mkdir(parents=True)
        (pkg / "Tests" / "TargetBTests").mkdir(parents=True)
        (pkg / "Tests" / "TargetCTests").mkdir(parents=True)
        (pkg / "Package.swift").write_text(
            '// swift-tools-version: 6.0\n'
            'import PackageDescription\n'
            'let package = Package(name: "Pkg", targets: [\n'
            '    .testTarget(name: "TargetATests"),\n'
            '    .testTarget(name: "TargetBTests"),\n'
            '    .testTarget(name: "TargetCTests"),\n'
            '])\n',
            encoding="utf-8",
        )
        (pkg / "Tests" / "TargetATests" / "A.swift").write_text(
            "struct AlphaSuite { @Test func specialNeedle() {} }\n", encoding="utf-8"
        )
        (pkg / "Tests" / "TargetBTests" / "B.swift").write_text(
            "struct BetaSuite { @Test func other() {} }\n", encoding="utf-8"
        )
        (pkg / "Tests" / "TargetCTests" / "C.swift").write_text(
            "struct GammaSuite { @Test func third() {} }\n", encoding="utf-8"
        )
        return pkg

    def test_strict_subset_targets_resolved(self):
        with tempfile.TemporaryDirectory() as tmp:
            pkg = self.make_pkg(Path(tmp))
            self.assertEqual(sss.targets_for_filters(pkg, ["AlphaSuite"]), ["TargetATests"])
            self.assertEqual(sss.targets_for_filters(pkg, ["AlphaSuite", "BetaSuite"]), ["TargetATests", "TargetBTests"])
            self.assertEqual(sss.targets_for_filters(pkg, ["TargetATests.AlphaSuite/specialNeedle"]), ["TargetATests"])
            self.assertEqual(sss.targets_for_filters(pkg, ["each:Beta"]), ["TargetBTests"])
            self.assertEqual(sss.targets_for_filters(pkg, ["specialNeedle"]), ["TargetATests"])
            self.assertIsNone(sss.targets_for_filters(pkg, ["AlphaSuite", "BetaSuite", "GammaSuite"]))
            self.assertIsNone(sss.targets_for_filters(pkg, ["Alpha|Beta"]))
            self.assertIsNone(sss.targets_for_filters(pkg, ["NoSuchSuite"]))
            done = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/swift_static_suites.py"), "targets", str(pkg), "AlphaSuite,BetaSuite"],
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(done.stdout.splitlines(), ["TargetATests", "TargetBTests"])

    def test_exact_suites_avoids_substring_and_method_false_positives(self):
        with tempfile.TemporaryDirectory() as tmp:
            pkg = self.make_pkg(Path(tmp))
            (pkg / "Tests" / "TargetBTests" / "Sub.swift").write_text(
                "struct SubAlphaSuite { @Test func x() {} }\n"
                "enum Outer { @Suite struct InnerSuite { @Test func y() {} } }\n",
                encoding="utf-8",
            )
            # Substring mode pulls in TargetBTests (SubAlphaSuite); exact mode builds only TargetATests.
            self.assertEqual(sss.targets_for_filters(pkg, ["AlphaSuite"]), ["TargetATests", "TargetBTests"])
            self.assertEqual(sss.targets_for_filters(pkg, ["AlphaSuite"], exact_suites=True), ["TargetATests"])
            self.assertEqual(sss.targets_for_filters(pkg, ["TargetATests.AlphaSuite"], exact_suites=True), ["TargetATests"])
            self.assertEqual(sss.targets_for_filters(pkg, ["Outer.InnerSuite"], exact_suites=True), ["TargetBTests"])
            self.assertEqual(sss.targets_for_filters(pkg, ["TargetBTests.Outer.InnerSuite"], exact_suites=True), ["TargetBTests"])
            self.assertEqual(sss.targets_for_filters(pkg, ["InnerSuite"], exact_suites=True), ["TargetBTests"])
            # Bare method names and unknown suites return None in exact mode.
            self.assertIsNone(sss.targets_for_filters(pkg, ["specialNeedle"], exact_suites=True))
            self.assertIsNone(sss.targets_for_filters(pkg, ["NoSuchSuite"], exact_suites=True))
            done = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/swift_static_suites.py"), "targets", "--exact-suites", str(pkg), "AlphaSuite"],
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(done.stdout.splitlines(), ["TargetATests"])

    def test_single_test_target_package_returns_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            (pkg / "Tests" / "OnlyTests").mkdir(parents=True)
            (pkg / "Package.swift").write_text('.testTarget(name: "OnlyTests")\n', encoding="utf-8")
            (pkg / "Tests" / "OnlyTests" / "O.swift").write_text("struct OnlySuite { @Test func a() {} }\n", encoding="utf-8")
            self.assertIsNone(sss.targets_for_filters(pkg, ["OnlySuite"]))

    def test_needs_tui_fail_closed_and_skips_clean_suites(self):
        with tempfile.TemporaryDirectory() as tmp:
            pkg = self.make_pkg(Path(tmp))
            (pkg / "Tests" / "TargetCTests" / "Daemon.swift").write_text(
                'struct LiveDaemonSuite { @Test func run() { _ = "CMUX_NEXT_TUI_TREE_PATH" } }\n',
                encoding="utf-8",
            )
            # Explicit suites without TUI markers -> False (no-tui).
            self.assertFalse(sss.suites_need_same_tree_tui(pkg, ["AlphaSuite", "TargetBTests.BetaSuite"]))
            self.assertFalse(sss.suites_need_same_tree_tui(pkg, ["TargetATests"]))
            self.assertFalse(sss.suites_need_same_tree_tui(pkg, ["AlphaSuite/specialNeedle()"]))
            # Suite or target referencing a TUI marker -> True (needs-tui).
            self.assertTrue(sss.suites_need_same_tree_tui(pkg, ["LiveDaemonSuite"]))
            self.assertTrue(sss.suites_need_same_tree_tui(pkg, ["TargetCTests"]))
            self.assertTrue(sss.suites_need_same_tree_tui(pkg, ["AlphaSuite,LiveDaemonSuite"]))
            # Ambiguous / unmatched / each: / regex / missing Tests -> fail closed (True).
            self.assertTrue(sss.suites_need_same_tree_tui(pkg, ["each:Alpha"]))
            self.assertTrue(sss.suites_need_same_tree_tui(pkg, ["Alpha|Beta"]))
            self.assertTrue(sss.suites_need_same_tree_tui(pkg, ["MissingSuite"]))
            self.assertTrue(sss.suites_need_same_tree_tui(Path(tmp) / "no-such-pkg", ["AlphaSuite"]))
            # CLI mode output contract.
            clean = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/swift_static_suites.py"), "needs-tui", str(pkg), "AlphaSuite,BetaSuite"],
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(clean.stdout.strip(), "no-tui")
            dirty = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/swift_static_suites.py"), "needs-tui", str(pkg), "LiveDaemonSuite"],
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(dirty.stdout.strip(), "needs-tui")


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_SWIFT_STATIC_SUITES_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('PlannerEmitsOnlyCompiledSuites', 'StepRefusesBeforeItsBuild'), ()))
    unittest.main()
