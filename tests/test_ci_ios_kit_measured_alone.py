#!/usr/bin/env python3
"""The kit's measured simulator tests run once more after the rest, alone, in every simulator run of the kit.

test-category: guard why=a frame's main-thread CPU time read beside the other @MainActor Feed suites measured their
work too (T43: FeedWebEngineBoundTests' scroll-in test, 12 moving frames past 16.7 ms together, none alone); gated on
CMUX_KIT_MEASURED_ALONE, it must still run alone in each simulator run, or nothing checks the budget

scripts/ci/ios_kit_measured_alone.py finds those tests in the sources (an @Test or @Suite attribute naming
CMUX_KIT_MEASURED_ALONE in an iOS-only kit test file) and runs them in an xcodebuild run of their own. This checks
its parser on the real tree and on edge cases, its filter selection, its run (with a fake xcodebuild and xcrun: the
variable and a width of 1 reach the test process, a skipped test fails the pass), and that every simulator runner of
the kit calls it.

    python3 tests/test_ci_ios_kit_measured_alone.py
"""

from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/ios_kit_measured_alone.py"
SCROLL_IN = "CmuxMobileLiveTests/FeedWebEngineBoundTests/aRowThatScrollsInAndMeasuresCostsTheMovingFeedNoFrame()"
# Every simulator run of the kit's tests: the kit workflow's Mac step and fallback, the PR pipeline's ios-kit step,
# the fleet simulator step (cmux ios verify, ios-live test) and the fast verdict.
RUNNERS = (
    "scripts/ci/ios-kit-sim-mac-test.sh",
    "ci/steps.toml",
    "scripts/ci/cmux-next-ios-sim.sh",
    "scripts/ci/ios_fast_verdict.sh",
)

spec = importlib.util.spec_from_file_location("ios_kit_measured_alone", SCRIPT)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class SourcesTest(unittest.TestCase):
    def test_the_real_tree_has_the_scroll_in_test_and_not_the_macos_footprint_test(self) -> None:
        ids = mod.measured_ids()
        self.assertIn(SCROLL_IN, ids)
        # AcpmuxHubMemCapTests builds for macOS too: the macOS serial pass (ci/steps.toml) runs it.
        self.assertFalse([i for i in ids if "AcpmuxHubMemCapTests" in i], ids)

    def test_every_gated_ios_only_file_gives_its_tests(self) -> None:
        for path in sorted(mod.TESTS.glob("*/**/*.swift")):
            text = path.read_text(encoding="utf-8", errors="replace")
            if mod.GATE not in text or not mod.ios_only(text):
                continue
            gated = sum(1 for line in text.splitlines() if mod.GATE in line and "environment" in line)
            ids = mod.file_ids(path.relative_to(mod.TESTS).parts[0], text)
            self.assertGreaterEqual(len(ids), gated, f"{path.relative_to(ROOT)}: {gated} gates, ids {ids}")

    def test_the_parser_reads_extensions_nesting_parameters_and_suites(self) -> None:
        text = """#if os(iOS)
import Testing

/// A class X in prose, and "struct Y" in a string, name no suite.
extension OuterTests {
    struct Frame {
        var index: Int
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                   "runs alone: struct Z"))
    func measured() async throws {}

    @Test func notMeasured() {}

    @Test(arguments: [1], .enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1"))
    func withArgument(_ value: Int, label other: [String: Int]) {}
}

@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1"))
struct WholeSuiteTests {
    @Test func one() {}
}

@Suite struct Plain {
    struct Inner {
        @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1")) func deep() {}
    }
}
#endif
"""
        self.assertEqual(mod.file_ids("T", text), [
            "T/OuterTests/measured()",
            "T/OuterTests/withArgument(_:label:)",
            "T/WholeSuiteTests",
            "T/Plain/Inner/deep()",
        ])

    def test_a_comment_above_the_ios_guard_keeps_the_file_ios_only(self) -> None:
        # AgentCardOpenGeometryTests.swift opens with a comment line above its `#if os(iOS)`: a gated test there was
        # skipped by the main run and never selected here.
        text = ('// These run in the iOS simulator test pass.\n#if os(iOS)\nimport Testing\n@Suite struct S {\n'
                '    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1", "why"),\n'
                '          arguments: [(1, 1), (3, 4)])\n    func f(a: Int, b: Int) {}\n}\n#endif\n')
        self.assertEqual(mod.file_ids("T", text), ["T/S/f(a:b:)"])

    def test_a_file_that_builds_for_macos_too_is_not_this_pass(self) -> None:
        text = 'import Testing\n@Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1"))\nfunc f() {}\n'
        self.assertEqual(mod.file_ids("T", text), [])


class SelectTest(unittest.TestCase):
    ids = ["A/S/one()", "A/S/two()", "B/X/three()"]

    def test_no_filter_or_only_skips_selects_what_the_skips_leave(self) -> None:
        self.assertEqual(mod.select(self.ids, []), self.ids)
        self.assertEqual(mod.select(self.ids, ["-skip-testing:B"]), ["A/S/one()", "A/S/two()"])

    def test_only_selects_by_path_prefix(self) -> None:
        self.assertEqual(mod.select(self.ids, ["-only-testing:A"]), ["A/S/one()", "A/S/two()"])
        self.assertEqual(mod.select(self.ids, ["-only-testing:A/S/two"]), ["A/S/two()"])
        self.assertEqual(mod.select(self.ids, ["-only-testing:A/S/two()"]), ["A/S/two()"])
        self.assertEqual(mod.select(self.ids, ["-only-testing:A/Other"]), [])
        # A name that only starts like a suite is not that suite.
        self.assertEqual(mod.select(self.ids, ["-only-testing:A/St"]), [])


def tree(result: str) -> dict:
    return {"testNodes": [{"nodeType": "Test Plan", "name": "CmuxMobileKit", "children": [
        {"nodeType": "Unit test bundle", "name": "CmuxMobileLiveTests", "children": [
            {"nodeType": "Test Suite", "name": "FeedWebEngineBoundTests", "children": [
                {"nodeType": "Test Case", "name": "aRowThatScrollsInAndMeasuresCostsTheMovingFeedNoFrame()",
                 "nodeIdentifier": "FeedWebEngineBoundTests/aRowThatScrollsInAndMeasuresCostsTheMovingFeedNoFrame()",
                 "result": result,
                 "children": [{"nodeType": "Failure Message", "name": "12 moving frames past 16.7 ms"}]
                 if result == "Failed" else []}]}]}]}]}


class RunTest(unittest.TestCase):
    def run_helper(self, result: str, *filters: str, xcodebuild_exit: int = 0) -> tuple[int, str, dict]:
        # The fake result tree holds the scroll-in test alone: a run with no -only-testing of its own picks it, not
        # every measured test the real tree has (each would read as not run).
        if not any(f.startswith(mod.ONLY) for f in filters):
            filters = (mod.ONLY + "CmuxMobileLiveTests/FeedWebEngineBoundTests", *filters)
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            record = Path(tmp) / "xcodebuild.json"
            (bin_dir / "xcodebuild").write_text(
                "#!/usr/bin/env python3\nimport json, os, sys\n"
                f"json.dump({{'args': sys.argv[1:], 'env': {{k: v for k, v in os.environ.items() if k.startswith('TEST_RUNNER_')}}}}, "
                f"open({str(record)!r}, 'w'))\nsys.exit({xcodebuild_exit})\n")
            (bin_dir / "xcrun").write_text(f"#!/bin/sh\ncat {tmp}/tree.json\n")
            (Path(tmp) / "tree.json").write_text(json.dumps(tree(result)))
            for name in ("xcodebuild", "xcrun"):
                (bin_dir / name).chmod((bin_dir / name).stat().st_mode | stat.S_IEXEC)
            summary = Path(tmp) / "summary.md"
            env = dict(os.environ, PATH=f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}")
            done = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "run", "--result", str(Path(tmp) / "r.xcresult"),
                 "--summary", str(summary), *filters, "--", "xcodebuild", "test-without-building", "-scheme", "K"],
                capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
            seen = json.loads(record.read_text()) if record.exists() else {}
            return done.returncode, done.stdout + done.stderr + summary.read_text(), seen

    def test_a_passing_test_passes_and_runs_alone_with_the_variable(self) -> None:
        code, out, seen = self.run_helper("Passed", "-skip-testing:CmuxMobileInstantPerfTests")
        self.assertEqual(code, 0, out)
        self.assertEqual(seen["env"]["TEST_RUNNER_CMUX_KIT_MEASURED_ALONE"], "1")
        self.assertEqual(seen["env"]["TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"], "1")
        self.assertIn("-only-testing:" + SCROLL_IN, seen["args"])
        self.assertIn("-resultBundlePath", seen["args"])
        self.assertNotIn("-skip-testing:CmuxMobileInstantPerfTests", seen["args"])
        self.assertIn("kit tests measured alone (1)", out)

    def test_a_failure_fails_and_is_named(self) -> None:
        code, out, _ = self.run_helper("Failed", xcodebuild_exit=65)
        self.assertEqual(code, 1, out)
        self.assertIn("aRowThatScrollsInAndMeasuresCostsTheMovingFeedNoFrame", out)
        self.assertIn("12 moving frames past 16.7 ms", out)

    def test_a_skipped_test_fails_the_pass(self) -> None:
        # The variable never reached the test process: the gate skipped it, and a green pass would check nothing.
        code, out, _ = self.run_helper("Skipped")
        self.assertEqual(code, 1, out)
        self.assertIn("did not run", out)

    def test_a_filter_that_selects_none_runs_nothing(self) -> None:
        code, out, seen = self.run_helper("Passed", "-only-testing:CmuxMobileShellTests")
        self.assertEqual(code, 0, out)
        self.assertEqual(seen, {})
        self.assertIn("none selected", out)

    def test_the_command_takes_no_filter_of_its_own(self) -> None:
        done = subprocess.run([sys.executable, "-I", str(SCRIPT), "run", "--result", "r", "--", "xcodebuild",
                               "-only-testing:CmuxMobileLiveTests"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(done.returncode, 2, done.stderr)


class RunnersTest(unittest.TestCase):
    def test_every_simulator_runner_of_the_kit_runs_the_measured_pass(self) -> None:
        for name in RUNNERS:
            text = (ROOT / name).read_text()
            self.assertIn("ios_kit_measured_alone.py", text, f"{name} runs the kit's simulator tests without the "
                          "measured tests' own pass (scripts/ci/ios_kit_measured_alone.py run)")

    def test_the_macos_serial_pass_runs_every_suite_that_holds_its_times_there(self) -> None:
        # A suite whose times are held only when it runs alone (`holdsTimes`) is held nowhere if no serial pass
        # names it. Beside the other suites its 3 s bound read its neighbours' work (cmux#87912's four reds).
        suites = [path.stem for path in sorted(mod.TESTS.glob("*/**/*.swift"))
                  if "holdsTimes ||" in path.read_text(encoding="utf-8", errors="replace")]
        self.assertIn("ChatLongTurnMiddleLiveTests", suites)
        for name in ("ci/steps.toml", ".github/workflows/cmux-next-ios-kit.yml"):
            passes = [part for part in (ROOT / name).read_text().replace("\\\n", " ").splitlines()
                      if "swift test" in part and "--no-parallel" in part]
            self.assertEqual(len(passes), 1, name)
            for suite in suites:
                self.assertIn(f"--filter {suite}", passes[0], f"{name}: the serial pass never runs {suite}")

    def test_the_ios_kit_step_routes_on_the_helper(self) -> None:
        text = (ROOT / "ci/steps.toml").read_text()
        step = text.split("[step.ios-kit]", 1)[1].split("\n[step.", 1)[0]
        self.assertIn('"scripts/ci/ios_kit_measured_alone.py"', step)


if __name__ == "__main__":
    unittest.main()
