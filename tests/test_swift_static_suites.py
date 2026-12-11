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
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import swift_static_suites as sss  # noqa: E402

spec = importlib.util.spec_from_file_location("gate_plan", ROOT / "scripts" / "cmux-next" / "gate-plan.py")
gate_plan = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate_plan)

CMUXNEXT = ROOT / "Packages" / "macOS" / "CmuxNext"


def every_suite(target: str) -> list[str]:
    graph = gate_plan.route_mod.load_graph(ROOT)
    return gate_plan.suite_filters(graph, target, [], every=True)[0]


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

    def test_unreadable_condition_counts_as_compiled(self):
        self.assertTrue(sss.condition_holds("SOMETHING >= 3", set()))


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


if __name__ == "__main__":
    unittest.main()
