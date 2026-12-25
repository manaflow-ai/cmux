#!/usr/bin/env python3
"""Suites that hold the test process's main thread for minutes run in a process of their own.

Each Core Animation commit in the shared swift test process lays out every window it holds:
SidebarHugeGroupTests.oneGroup10k (about 1 s alone) and SidebarLagTests held the main thread for 5 to 11+
minutes there, and RemoteVideoPageTests' WebKit downloads held it in a kernel call for 300+ s. Every
main-actor test beside them stalled and the stuck watchdog killed the run. scripts/cmux-next/main-thread-heavy-suites.py
names them from the test sources; the broad pass skips them and a serial step runs them.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import re
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from cmux_next_step_text import step_run  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next.yml"
SCRIPT = ROOT / "scripts" / "cmux-next" / "main-thread-heavy-suites.py"
TESTS = ROOT / "Packages" / "macOS" / "CmuxNext" / "Tests"
VAR = "CMUX_NEXT_MAIN_THREAD_HEAVY"

spec = importlib.util.spec_from_file_location("heavy", SCRIPT)
heavy = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = heavy  # a @dataclass reads its module from sys.modules
spec.loader.exec_module(heavy)

shards_spec = importlib.util.spec_from_file_location("heavy_shards", SCRIPT.with_name("swift-test-shards.py"))
shards = importlib.util.module_from_spec(shards_spec)
sys.modules[shards_spec.name] = shards
shards_spec.loader.exec_module(shards)


class HeavySuites(unittest.TestCase):
    def test_the_suites_that_stalled_the_shared_pass_are_found(self) -> None:
        found = {f"{t}.{n}" for t, n in heavy.heavy_suites(TESTS)}
        for suite in ("CmuxNextBrowserTests.RemoteVideoPageTests", "CmuxNextAppTests.SidebarHugeGroupTests",
                      "CmuxNextAppTests.SidebarLagTests", "CmuxNextLayoutTests.LayoutDragBench"):
            self.assertIn(suite, found)
        self.assertNotIn("CmuxNextAppTests.TestProcessExitTests", found)

    def test_a_suite_that_uses_a_frame_driving_helper_is_heavy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "SomeTests"
            target.mkdir()
            (target / "Bench.swift").write_text("final class FooBench {\n    func drawFrame() { CATransaction.flush() }\n}\n")
            (target / "FooTests.swift").write_text("@MainActor @Suite struct FooTests {\n    @Test func a() { FooBench().drawFrame() }\n}\n")
            (target / "PlainTests.swift").write_text("struct PlainTests {\n    @Test func a() {}\n}\n")
            found = heavy.heavy_suites(Path(tmp))
        self.assertIn(("SomeTests", "FooTests"), found)
        self.assertNotIn(("SomeTests", "PlainTests"), found)
        self.assertNotIn(("SomeTests", "FooBench"), found)

    def test_frame_helpers_do_not_leak_between_test_modules(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for directory in ("AppTests", "BrowserTests", "TestSupport"):
                (root / directory).mkdir()
            unrelated = root / "AppTests" / "Bench.swift"
            unrelated.write_text("private final class FlippedView { func drawFrame() {} }\n")
            (root / "TestSupport" / "Shared.swift").write_text("class SharedBench { func drawFrame() {} }\n")
            (root / "BrowserTests" / "Views.swift").write_text(
                "struct PlainTests { private class FlippedView {}\n    @Test func view() { FlippedView() } }\n")
            (root / "BrowserTests" / "Bench.swift").write_text(
                "struct SharedTests { @Test func bench() { SharedBench() } }\n")
            expected = [("BrowserTests", "SharedTests")]
            self.assertEqual([suite for suite in heavy.heavy_suites(root) if suite[0] == "BrowserTests"], expected)
            read_text = Path.read_text

            def check_read(path, *args, **kwargs):
                self.assertNotEqual(path, unrelated)
                return read_text(path, *args, **kwargs)

            with mock.patch.object(Path, "read_text", check_read):
                self.assertEqual(heavy.heavy_suites(root, "BrowserTests"), expected)

    def test_a_nested_helper_type_is_not_read_as_a_suite(self) -> None:
        # run 40705037968 filtered on CmuxNextAppTests.Harness, a class nested in a suite: 0 tests ran.
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "SomeTests"
            target.mkdir()
            (target / "BarTests.swift").write_text(
                "@MainActor @Suite(.serialized)\nstruct BarTests {\n    @MainActor final class Harness {\n"
                "        func go() { CATransaction.flush() }\n    }\n    @Test func a() { Harness().go() }\n}\n")
            found = heavy.heavy_suites(Path(tmp))
        self.assertIn(("SomeTests", "BarTests"), found)
        self.assertNotIn(("SomeTests", "Harness"), found)

    def test_every_suite_found_is_a_top_level_type(self) -> None:
        for target, name in heavy.heavy_suites(TESTS):
            if (target, name) in heavy.ALWAYS:
                continue
            with self.subTest(suite=f"{target}.{name}"):
                files = (TESTS / target).rglob("*.swift")
                self.assertTrue(any(re.search(rf"^(?:@[^\n]*[ \t])?(?:\w+[ \t]+)*(?:struct|class|enum|actor)[ \t]+{name}\b",
                                              f.read_text(errors="replace"), re.M) for f in files))

    def test_the_pattern_matches_whole_suite_names_only(self) -> None:
        pattern = heavy.pattern([("CmuxNextAppTests", "SidebarLagTests")])
        self.assertRegex("CmuxNextAppTests.SidebarLagTests/aTest()", pattern)
        self.assertNotRegex("CmuxNextAppTests.SidebarLagTestsExtra/aTest()", pattern)


class Limits(unittest.TestCase):
    def test_the_suites_the_frame_scan_misses_are_heavy(self) -> None:
        # #26809 run 40874507839: shard 7 starved in SidebarIncrementalMatchesRebuildGapsTests' layout and shard
        # 11 in ClassicUpgradeHugeSimulationTests' commits until the stuck watchdog ended each shard.
        found = {f"{t}.{n}" for t, n in heavy.heavy_suites(TESTS)}
        for suite in ("CmuxNextAppTests.SidebarIncrementalMatchesRebuildTests",
                      "CmuxNextAppTests.SidebarIncrementalMatchesRebuildGapsTests",
                      "CmuxNextAppTests.ClassicUpgradeHugeSimulationTests"):
            self.assertIn(suite, found)

    def test_the_suites_that_fail_only_in_a_shared_process_get_their_own(self) -> None:
        # Each passes alone and fails in its shard's shared process on the base too (fleet steps 49135e36f49c
        # and f873ee9fe21e): the heavy step's fresh process per suite is how they pass.
        found = set(heavy.heavy_suites(TESTS))
        for target, name in heavy.OWN_PROCESS:
            with self.subTest(suite=f"{target}.{name}"):
                self.assertIn((target, name), found)
                self.assertTrue(any(re.search(rf"^(?:@[^\n]*[ \t])?(?:\w+[ \t]+)*struct[ \t]+{name}\b",
                                              f.read_text(errors="replace"), re.M)
                                    for f in (TESTS / target).rglob("*.swift")), "no such suite: drop it from OWN_PROCESS")

    def test_a_suite_kept_in_the_shared_pass_is_not_heavy(self) -> None:
        # WindowScreenshotTests uses CATransaction.flush() but passes only in the shared pass on CI (#26809).
        found = set(heavy.heavy_suites(TESTS))
        for target, name in heavy.SHARED:
            with self.subTest(suite=f"{target}.{name}"):
                self.assertNotIn((target, name), found)
                self.assertTrue(any(heavy.FRAME_DRIVERS.search(f.read_text(errors="replace"))
                                    for f in (TESTS / target).rglob(f"{name}.swift")), "no longer frame-driving: drop it from SHARED")

    def test_home_sheet_latency_runs_outside_the_shared_app_shard(self) -> None:
        suites = heavy.heavy_suites(TESTS, "CmuxNextAppTests")
        self.assertRegex("CmuxNextAppTests.HomeSheetOpensInstantlyTests/inviteShowsInTheCallsFrameAndItsFieldTakesTheFirstKey()",
                         heavy.pattern(suites))
        self.assertIn(("CmuxNextAppTests", "HomeSheetOpensInstantlyTests"), suites)

    def test_a_suite_with_its_own_time_limit_gets_watchdog_limits_above_it(self) -> None:
        # Its 15-minute .timeLimit: Swift Testing reports a slow test before the watchdog ends the process.
        self.assertEqual(heavy.suite_time_limit(TESTS, "CmuxNextAppTests", "ClassicUpgradeHugeSimulationTests"), 900)
        self.assertEqual(heavy.limits(TESTS, "CmuxNextAppTests", "ClassicUpgradeHugeSimulationTests"), (1200, 1020))
        self.assertEqual(heavy.limits(TESTS, "CmuxNextAppTests", "SidebarLagTests"),
                         (heavy.HANG_SECONDS, heavy.STUCK_SECONDS))

    def test_timeout_lookup_reads_each_selected_target_file_at_most_once(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "SomeTests"
            target.mkdir()
            a = target / "A.swift"
            b = target / "B.swift"
            a.write_text("struct LaterTests {}\n"
                         "@Suite(.timeLimit(.minutes(15)))\nstruct LongTests {}\n"
                         "@Suite(.timeLimit(.minutes(0)))\nstruct ZeroTests {}\n")
            b.write_text("@Suite(.timeLimit(.minutes(12)))\nstruct LaterTests {}\n"
                         "@Suite(.timeLimit(.minutes(20)))\nstruct LongTests {}\n"
                         "@Suite(.timeLimit(.minutes(15)))\nstruct ZeroTests {}\n"
                         "struct PlainTests {}\n")
            other = root / "OtherTests"
            other.mkdir()
            (other / "A.swift").write_text("@Suite(.timeLimit(.minutes(99)))\nstruct LongTests {}\n")
            suites = [("SomeTests", name) for name in
                      ("LaterTests", "LongTests", "ZeroTests", "PlainTests", "MissingTests", "LongTests")]
            calls = []
            read_text = Path.read_text

            def count_read(path, *args, **kwargs):
                calls.append(path)
                return read_text(path, *args, **kwargs)

            with mock.patch.object(Path, "read_text", count_read):
                declared = heavy.suite_time_limits(root, suites)
            self.assertEqual(calls, [a, b])
            self.assertEqual(declared, {("SomeTests", "LaterTests"): 720,
                                        ("SomeTests", "LongTests"): 900,
                                        ("SomeTests", "ZeroTests"): 0})
            self.assertEqual(heavy.watchdog_limits(declared["SomeTests", "LongTests"]), (1200, 1020))
            self.assertEqual(heavy.watchdog_limits(declared.get(("SomeTests", "PlainTests"), 0)),
                             (heavy.HANG_SECONDS, heavy.STUCK_SECONDS))

    def test_runs_lists_every_heavy_suite_with_its_limits(self) -> None:
        out = subprocess.run([sys.executable, "-I", str(SCRIPT), str(TESTS), "--runs"], capture_output=True, text=True,
                             check=True).stdout.splitlines()
        self.assertEqual([line.split()[0] for line in out], [f"{t}.{n}" for t, n in heavy.heavy_suites(TESTS)])
        self.assertIn("CmuxNextAppTests.ClassicUpgradeHugeSimulationTests 1200 1020", out)
        self.assertTrue(all(len(line.split()) == 3 for line in out))


# Stands in for swift-test-with-hang-sampler.sh: notes when each suite started and ended. A suite named Hung never ends
# by itself, and its own limit ends it, as the sampler does.
WRAPPER = r"""#!/usr/bin/env python3
import os, pathlib, sys, time
name = sys.argv[sys.argv.index("--filter") + 1].replace("\\b", "").replace("\\", "")
notes = pathlib.Path(os.environ["HEAVY_NOTES"])
began = time.time()
print("\u25c7 Test run started.", flush=True)
time.sleep(float(os.environ["CMUX_NEXT_TEST_HANG_SECONDS"]) if "Hung" in name else 0.6)
(notes / name).write_text(f"{began} {time.time()}")
if "Empty" not in name:
    print("\u2714 Test run with 1 test in 1 suite passed after 0.6 seconds.")
sys.exit(1 if "Hung" in name else 0)
"""


class SideBySide(unittest.TestCase):
    def run_groups(self, groups, end=None, leave=0.0):
        with tempfile.TemporaryDirectory() as tmp:
            wrapper, notes = Path(tmp) / "wrapper.py", Path(tmp) / "notes"
            wrapper.write_text(WRAPPER)
            wrapper.chmod(0o755)
            notes.mkdir()
            out = io.StringIO()
            with mock.patch.dict("os.environ", {"HEAVY_NOTES": str(notes)}), contextlib.redirect_stdout(out):
                code = shards.run_heavy(groups, str(wrapper), end, leave)
            return code, out.getvalue(), {f.name: tuple(map(float, f.read_text().split())) for f in notes.iterdir()}

    @staticmethod
    def row(name: str, hang: float = 30) -> dict:
        return {"suite": f"SomeTests.{name}", "hang": hang, "stuck": hang, "alone": False}

    def test_a_hung_suite_ends_alone_and_the_others_run(self) -> None:
        code, out, ran = self.run_groups([([self.row("HungTests", 2), self.row("GoodTests"), self.row("LaterTests")], 1)])
        self.assertEqual(code, 1)
        self.assertEqual(set(ran), {"SomeTests.HungTests", "SomeTests.GoodTests", "SomeTests.LaterTests"})
        self.assertEqual(re.findall(r"suite red::(\S+)", out), ["SomeTests.HungTests"])

    def test_a_suite_whose_filter_finds_no_test_is_red(self) -> None:
        # TabHoverCardTimingTests moved to another target and its process ran no test, with exit 0.
        code, out, _ = self.run_groups([([self.row("EmptyTests"), self.row("GoodTests")], 2)])
        self.assertEqual(code, 1)
        self.assertEqual(re.findall(r"suite ran no test::(\S+)", out), ["SomeTests.EmptyTests"])

    def test_a_suite_starts_its_own_test_bundle_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tool = Path(tmp) / "product.py"
            tool.write_text("import sys\nprint(sys.argv[2].split('.')[0] + 'Bundle')\n")
            self.assertEqual(shards.product_args(tool, "SomeTests.GoodTests"), ["--test-product", "SomeTestsBundle"])
            tool.write_text("raise SystemExit(1)\n")
            self.assertEqual(shards.product_args(tool, "SomeTests.GoodTests"), [])
            self.assertEqual(shards.product_args(Path(tmp) / "none.py", "SomeTests.GoodTests"), [])

    def test_the_timed_suites_run_with_nothing_beside_them(self) -> None:
        beside = [self.row(f"Plain{i}Tests") for i in range(3)]
        timed = [self.row(f"Timed{i}Tests") for i in range(2)]
        code, _, ran = self.run_groups([(beside, 3), (timed, 1)])
        self.assertEqual(code, 0)
        spans = sorted((began, ended, name) for name, (began, ended) in ran.items())
        plain = [s for s in spans if "Plain" in s[2]]
        self.assertTrue(any(b[0] < a[1] for a, b in zip(plain, plain[1:])), "no two plain suites ran at once")
        for began, ended, name in spans:
            if "Timed" in name:
                self.assertFalse([n for b, e, n in spans if n != name and b < ended and began < e], name)

    def test_a_suite_that_no_longer_fits_is_named_and_red(self) -> None:
        code, out, ran = self.run_groups([([self.row("LongTests", 900), self.row("GoodTests", 5)], 2)], time.time() + 60)
        self.assertEqual((code, set(ran)), (1, {"SomeTests.GoodTests"}))
        self.assertIn("1 suites did not fit", out)
        self.assertIn("SomeTests.LongTests", out)

    def test_a_suite_that_reads_a_clock_or_uses_a_timed_helper_runs_alone(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "SomeTests"
            target.mkdir()
            (target / "Stage.swift").write_text(
                "final class FrameStage {\n    func drawFrame() { CATransaction.flush(); _ = CACurrentMediaTime() }\n}\n")
            (target / "A.swift").write_text(
                "struct ClockTests {\n    @Test func a() { CATransaction.flush(); _ = ContinuousClock.now }\n}\n"
                "struct HelperTests {\n    @Test func a() { FrameStage().drawFrame() }\n}\n"
                "struct PlainTests {\n    @Test func a() { CATransaction.flush() }\n}\n")
            beside, alone = shards.heavy_plan(Path(tmp), "all")
        names = lambda rows: {r["suite"] for r in rows if r["suite"].startswith("SomeTests.")}
        self.assertEqual(names(alone), {"SomeTests.ClockTests", "SomeTests.HelperTests"})
        self.assertEqual(names(beside), {"SomeTests.PlainTests"})

    def test_every_heavy_suite_is_in_one_group(self) -> None:
        beside, alone = shards.heavy_plan(TESTS, "all")
        self.assertEqual(sorted(r["suite"] for r in beside + alone), sorted(f"{t}.{n}" for t, n in heavy.heavy_suites(TESTS)))
        self.assertTrue({f"{t}.{n}" for t, n in heavy.OWN_PROCESS} <= {r["suite"] for r in alone})
        self.assertGreater(len(beside), len(alone))


class Workflow(unittest.TestCase):
    def setUp(self) -> None:
        self.steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["swift-test"]["steps"]
        for s in self.steps:  # a moved step's commands, read from its script
            if "run" in s:
                s["run"] = step_run(s)
        self.names = [s.get("name", "") for s in self.steps]

    def step(self, prefix: str) -> dict:
        found = [s for s in self.steps if s.get("name", "").startswith(prefix)]
        self.assertEqual(len(found), 1, f"no single step named {prefix!r}")
        return found[0]

    def test_the_list_is_derived_before_the_broad_pass_which_skips_it(self) -> None:
        derive = self.step("Find the main-thread-heavy suites")
        self.assertIn("main-thread-heavy-suites.py", derive["run"])
        self.assertIn(f"{VAR}=", derive["run"])
        broad = self.step("Run package tests (changed suites first")
        self.assertLess(self.steps.index(derive), self.steps.index(broad))
        # Skipped only when there is something to skip: --skip "" skips every test.
        self.assertIn(f'[[ -z "${VAR}" ]] || heavy_skip=(--skip "${VAR}")', broad["run"])
        self.assertEqual(broad["run"].count(f'--skip "${VAR}"'), 1)
        self.assertEqual(broad["run"].count('${heavy_skip[@]+"${heavy_skip[@]}"}'), 2)

    def test_the_changed_suites_pass_skips_the_heavy_suites_too(self) -> None:
        # sr2 on #26809: a change touching AAGroupLineGalleryTests and SidebarScrollCostTests selected both into
        # the one changed-suites process, where the windows piled up again.
        broad = self.step("Run package tests (changed suites first")["run"]
        priority = broad[broad.index('--filter "$SWIFT_PRIORITY_FILTER"'):]
        self.assertTrue(priority.split("then", 1)[0].rstrip().endswith('${heavy_skip[@]+"${heavy_skip[@]}"};'))

    def test_only_the_selected_targets_heavy_suites_run(self) -> None:
        # sr2 on #26809: a control-only change ran all 56 heavy suites (AppKit benches, WebKit downloads).
        derive = self.step("Find the main-thread-heavy suites")["run"]
        self.assertEqual(derive.count('--targets "$SWIFT_TARGETS"'), 2)
        self.assertEqual(heavy.heavy_suites(TESTS, "CmuxNextControlTests"), [])
        browser = heavy.heavy_suites(TESTS, "CmuxNextBrowserTests CmuxNextControlTests")
        self.assertIn(("CmuxNextBrowserTests", "RemoteVideoPageTests"), browser)
        self.assertEqual({t for t, _ in browser}, {"CmuxNextBrowserTests"})
        self.assertGreater(len(heavy.heavy_suites(TESTS, "all")), len(browser))

    def test_a_serial_step_of_their_own_runs_them(self) -> None:
        own = self.step("Run main-thread-heavy suites in their own process")
        # One fresh process per suite: windows one suite leaves open slow every later one.
        if "swift-test-shards.py heavy" in own["run"]:
            self.assertIn('--targets "$SWIFT_TARGETS"', own["run"])
            self.assertIn("job_deadline_epoch", own["run"])
        else:  # the step script from before the runner could start them side by side: one after the other
            self.assertIn('main-thread-heavy-suites.py Tests --targets "$SWIFT_TARGETS" --runs', own["run"])
            self.assertIn("while read -r suite hang stuck; do", own["run"])
            self.assertIn('CMUX_NEXT_TEST_HANG_SECONDS="$hang" CMUX_NEXT_TEST_STUCK_SECONDS="$stuck"', own["run"])
            # The loop reads the list on stdin: no test process may read (and so eat) the rest of it.
            self.assertIn('--filter "${suite//./\\\\.}\\\\b" < /dev/null', own["run"])
            self.assertIn('exit "$status"', own["run"])
            self.assertIn("--no-parallel", own["run"])
        derive = self.step("Find the main-thread-heavy suites")
        self.assertIn(f"{VAR}_SUITES=", derive["run"])
        self.assertIn("swift-test-with-hang-sampler.sh", own["run"])
        self.assertIn("timeout-minutes", own)
        self.assertIn("!cancelled()", own["if"])


if __name__ == "__main__":
    unittest.main()
