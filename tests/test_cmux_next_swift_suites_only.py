#!/usr/bin/env python3
"""The fleet Swift step's suites-only mode (swift-test-fleet-step.sh and swift-test-fleet-wait.sh with SWIFT_SUITES_ONLY):
a pull request into feat-cmux-next runs only the Swift suites its change names, and the suite filter it sends to the
fleet stays within the 1024-byte env limit (cmux 2026-12-06-pr-swift-suites.md; scripts from manaflow-ai/cmux-infra#2038).
cmux's tests/test_cmux_next_pr_swift_suites.py keeps the workflow side: when cmux-next.yml schedules the step.

Usage: python3 tests/test_cmux_next_swift_suites_only.py
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]


def run_fleet_swift_suites(build_exit: int, broad_exit: int = 0, suite_exit: int = 0, extra_env: dict | None = None,
                           test_dirs: tuple[str, ...] = (), build_log_out: Path | None = None):
    """Run the fleet step through its gateway, replacing the commands that require a Mac."""
    steps = ROOT / "scripts/ci/cmux-next-steps"
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "scripts/ci").mkdir(parents=True)
        (root / "Packages/macOS/CmuxNext").mkdir(parents=True)
        for td in test_dirs:
            (root / "Packages/macOS/CmuxNext/Tests" / td).mkdir(parents=True, exist_ok=True)
        (root / "cmux-tui").mkdir()
        shutil.copyfile(ROOT / "scripts/ci/require_swift_test_execution.py",
                        root / "scripts/ci/require_swift_test_execution.py")
        shutil.copyfile(ROOT / "scripts/ci/swift-test-debug-info.sh",
                        root / "scripts/ci/swift-test-debug-info.sh")
        subprocess.run(["git", "init", "-q"], cwd=root, check=True)
        (root / "scripts/ci/timeout.sh").write_text(
            'shift 2\n'
            'case "$*" in\n'
            '  "swift build "*)\n'
            '    echo "BUILD: $*" >> "$RUNNER_TEMP/build_calls"\n'
            '    exit "$BUILD_EXIT" ;;\n'
            '  *"swift build "*--product*)\n'
            '    echo "BUILD: $*" >> "$RUNNER_TEMP/build_calls"\n'
            '    exit "$BUILD_EXIT" ;;\n'
            '  *swift-test-find-the-main-thread-heavy-suites.sh*)\n'
            '    echo "CMUX_NEXT_MAIN_THREAD_HEAVY=HeavyTests" >> "$GITHUB_ENV" ;;\n'
            '  *swift-test-package-tests.sh*)\n'
            '    touch "$RUNNER_TEMP/cmux-next-spilled-shards.json"\n'
            '    exit "$BROAD_EXIT" ;;\n'
            '  *"swift test list --skip-build"*)\n'
            '    echo "LIST: $*" >> "$RUNNER_TEMP/build_calls"\n'
            '    printf "%s\\n" "$DISCOVERY_OUTPUT" > "$RUNNER_TEMP/swift-priority-discovery.txt"\n'
            '    exit "${DISCOVERY_EXIT:-0}" ;;\n'
            '  *swift-test-with-hang-sampler.sh*--filter*)\n'
            '    echo "$*" >> "$RUNNER_TEMP/calls"\n'
            '    printf "%s\\n" "$SUITE_OUTPUT"\n'
            '    exit "${SUITE_EXIT:-0}" ;;\n'
            '  *require_swift_test_execution.py*) exec "$@" ;;\n'
            'esac\n'
        )
        client = root / "fleet-client"
        client.write_text('#!/usr/bin/env bash\nexec bash "$FLEET_STEP"\n')
        client.chmod(0o755)
        output, summary = root / "output", root / "summary"
        done = subprocess.run(
            ["bash", str(steps / "swift-test-fleet-wait.sh")],
            cwd=root,
            env={
                "PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "GITHUB_OUTPUT": str(output),
                "GITHUB_STEP_SUMMARY": str(summary), "CMUX_CI_CLIENT": str(client), "REF": "f" * 40,
                "FLEET_STEP": str(steps / "swift-test-fleet-step.sh"), "SWIFT_TARGETS": "all",
                "BUILD_EXIT": str(build_exit), "BROAD_EXIT": str(broad_exit), "SUITE_EXIT": str(suite_exit),
                "SUITE_OUTPUT": "✔ Test run with 4 tests in 1 suite passed after 0.010 seconds.",
                "DISCOVERY_OUTPUT": "\n".join(f"BrowserTests.{name}/runs()" for name in
                                             ("BrowserSharedStoresTests", "OneTimeCodeFieldScriptTests",
                                              "VerificationFieldAnchorTests", "VerificationPageScriptsTests",
                                              "HeavyTests")),
                **(extra_env or {}),
            },
            capture_output=True, text=True, timeout=15,
        )
        rows = re.findall(r"^- (.*): exit (\d+) \(\d+s\)$", summary.read_text(), re.MULTILINE)
        if extra_env is None:
            return done.returncode, output.read_text().strip(), rows
        if build_log_out is not None:
            bc = root / "build_calls"
            build_log_out.write_text(bc.read_text() if bc.exists() else "")
        calls = (root / "calls").read_text() if (root / "calls").exists() else ""
        return done.returncode, output.read_text().strip(), rows, calls


class SwiftSuitesOnly(unittest.TestCase):
    """cmux#75493 (a10c65b) changed CmuxNextBrowser and its tests; on its pull request only those suites should run."""

    PRIORITY = r".*(BrowserSharedStoresTests|OneTimeCodeFieldScriptTests|VerificationFieldAnchorTests|VerificationPageScriptsTests)\."

    def capture_filter(self, priority):
        with tempfile.TemporaryDirectory() as tmp:
            client = Path(tmp) / "client"
            client.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$@" > "$ARGS_OUT"\nexit 0\n')
            client.chmod(0o755)
            done = subprocess.run(["bash", str(ROOT / "scripts/ci/cmux-next-steps/swift-test-fleet-wait.sh")],
                                  env={"PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "CMUX_CI_CLIENT": str(client),
                                       "REF": "f" * 40, "SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": priority,
                                       "ARGS_OUT": str(Path(tmp) / "args"), "GITHUB_OUTPUT": str(Path(tmp) / "out"),
                                       "GITHUB_STEP_SUMMARY": str(Path(tmp) / "summary")},
                                  capture_output=True, text=True, timeout=15)
            args_path = Path(tmp) / "args"
            args = args_path.read_text().splitlines() if args_path.exists() else []
            return done, args, (Path(tmp) / "out").read_text()

    def test_suite_boundaries_match_swift_testing_and_xctest_without_suffix_matches(self):
        expected = "[./](AlphaTests|BetaTests)[./]"
        for original in (r".*(AlphaTests|BetaTests)\.", expected):
            with self.subTest(original=original):
                done, args, _ = self.capture_filter(original)
                self.assertIn("SWIFT_PRIORITY_FILTER=" + expected, args)
                self.assertRegex("ATests.AlphaTests/succeeds()", expected)
                self.assertRegex("ATests.BetaTests.testExample", expected)
                self.assertNotRegex("ATests.OtherAlphaTests/other()", expected)
                self.assertNotRegex("ATests.AlphaTestsExtra/other()", expected)

    def test_a_filter_past_the_fleet_env_limit_keeps_the_suites_that_fit(self):
        suites = [f"Suite{i:02d}WithALongEnoughNameTests" for i in range(40)]
        for original in (".*(" + "|".join(suites) + r")\.", "[./](" + "|".join(suites) + ")[./]"):
            with self.subTest(original=original):
                self.assertGreater(len(original), 1024)
                done, args, _ = self.capture_filter(original)
                sent = next(a for a in args if a.startswith("SWIFT_PRIORITY_FILTER="))[len("SWIFT_PRIORITY_FILTER="):]
                self.assertLessEqual(len(sent.encode()), 1024)
                self.assertTrue(sent.startswith("[./](Suite00WithALongEnoughNameTests|") and sent.endswith(")[./]"), sent)
                self.assertIn("left out to keep the filter within 1024 bytes", done.stdout)
                self.assertIn("SWIFT_SUITES_ONLY=1", args)

    def test_invalid_or_empty_filter_fails_before_dispatch(self):
        for original in ("", ".*(AlphaTests|)\\.", "arbitrary regex"):
            with self.subTest(original=original):
                done, args, verdict = self.capture_filter(original)
                self.assertEqual(done.returncode, 1)
                self.assertEqual(args, [])
                self.assertIn("verdict=fail", verdict)

    def test_suites_only_runs_the_changed_suites_and_nothing_else(self):
        status, verdict, rows, calls = run_fleet_swift_suites(
            build_exit=0, extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": self.PRIORITY})
        self.assertEqual((status, verdict), (0, "verdict=pass"))
        self.assertEqual([name for name, _ in rows], ["Select Xcode", "Web bundles", "Build package and tests",
                                                      "Compile string catalogs into the resource bundles",
                                                      "Find the main-thread-heavy suites",
                                                      "Discover compiled Swift tests",
                                                      "Verify selected Swift suites exist",
                                                      "Run the changed Swift suites",
                                                      "Verify changed Swift test execution"])
        # The suites the full pass runs in processes of their own stay out of the shared run.
        boundary = self.PRIORITY.replace(".*(", "[./](").replace(r")\.", ")[./]")
        self.assertIn(f"--filter {boundary} --skip CloudBringBackTests|CommitBoundaryAppKitTests|HeavyTests", calls)
        status, verdict, rows, _ = run_fleet_swift_suites(
            build_exit=0, suite_exit=3, extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": self.PRIORITY})
        self.assertEqual((status, verdict), (1, "verdict=fail"))
        self.assertEqual(rows[-1], ("Run the changed Swift suites", "3"))


    def test_missing_suite_stops_before_test_execution(self):
        status, verdict, rows, calls = run_fleet_swift_suites(
            build_exit=0, extra_env={"SWIFT_SUITES_ONLY": "1",
                                     "SWIFT_PRIORITY_FILTER": "[./](BrowserSharedStoresTests|MissingTests)[./]"})
        self.assertEqual((status, verdict), (1, "verdict=fail"))
        self.assertEqual(rows[-1], ("Verify selected Swift suites exist", "1"))
        self.assertEqual(calls, "")

    def test_discovery_failure_stops_before_test_execution(self):
        status, verdict, rows, calls = run_fleet_swift_suites(
            build_exit=0, extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": self.PRIORITY,
                                     "DISCOVERY_EXIT": "9"})
        self.assertEqual((status, verdict), (1, "verdict=fail"))
        self.assertEqual(rows[-1], ("Discover compiled Swift tests", "9"))
        self.assertEqual(calls, "")

    def test_isolated_suite_is_deferred_but_only_with_an_active_suite(self):
        for priority, expected in (("[./](BrowserSharedStoresTests|HeavyTests)[./]", 0),
                                   ("[./](HeavyTests)[./]", 1)):
            with self.subTest(priority=priority):
                status, verdict, rows, calls = run_fleet_swift_suites(
                    build_exit=0, extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": priority})
                self.assertEqual(status, expected)
                self.assertEqual(verdict, "verdict=pass" if expected == 0 else "verdict=fail")
                self.assertEqual(bool(calls), expected == 0)

    def test_zero_or_all_skipped_tests_cannot_be_a_pass(self):
        for output in ("✔ Test run with 0 tests passed after 0.001 seconds.",
                       '➜ Test example() skipped: "requires display"\n'
                       "✔ Test run with 1 test in 1 suite passed after 0.001 seconds."):
            with self.subTest(output=output):
                status, verdict, rows, _ = run_fleet_swift_suites(
                    build_exit=0, extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": self.PRIORITY,
                                             "SUITE_OUTPUT": output})
                self.assertEqual((status, verdict), (1, "verdict=fail"))
                self.assertEqual(rows[-1], ("Verify changed Swift test execution", "1"))

    def test_a_selected_run_with_missing_target_selection_cannot_pass(self):
        status, verdict, rows, _ = run_fleet_swift_suites(
            build_exit=0, extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": self.PRIORITY,
                                     "SWIFT_TARGETS": ""})
        self.assertEqual((status, verdict), (1, "verdict=fail"))
        self.assertIn(("SWIFT_TARGETS", "2"), rows)

    def test_suites_only_scoped_targets_build_and_run_only_selected_products(self):
        with tempfile.TemporaryDirectory() as tmp:
            build_log = Path(tmp) / "build_calls"
            status, verdict, rows, calls = run_fleet_swift_suites(
                build_exit=0,
                extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_TARGETS": "BrowserTests",
                           "SWIFT_PRIORITY_FILTER": self.PRIORITY, "CMUX_CI_CPU_BUDGET": "6"},
                test_dirs=("BrowserTests", "UnrelatedTests"),
                build_log_out=build_log,
            )
            builds = build_log.read_text()
        self.assertEqual((status, verdict), (0, "verdict=pass"))
        self.assertIn("BUILD: swift build -debug-info-format none", builds)
        self.assertIn("--jobs 6 --product BrowserTests", builds)
        self.assertNotIn("--build-tests", builds)
        self.assertIn("LIST:", builds)
        self.assertIn("--test-product \"$p\"", builds)
        self.assertTrue(builds.rstrip().endswith("BrowserTests"), builds)
        self.assertIn("--test-product BrowserTests", calls)
        self.assertIn("-debug-info-format none", calls)
        self.assertIn("--jobs 6", calls)
        self.assertNotIn("UnrelatedTests", builds)
        self.assertNotIn("UnrelatedTests", calls)

    def test_suites_only_multi_target_only_runs_products_with_matching_tests(self):
        status, verdict, rows, calls = run_fleet_swift_suites(
            build_exit=0,
            extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_TARGETS": "BrowserTests OtherTests",
                       "SWIFT_PRIORITY_FILTER": self.PRIORITY},
            test_dirs=("BrowserTests", "OtherTests"),
        )
        self.assertEqual((status, verdict), (0, "verdict=pass"))
        # DISCOVERY_OUTPUT only contains BrowserTests.*, so OtherTests is not redundantly launched.
        self.assertIn("--test-product BrowserTests", calls)
        self.assertNotIn("--test-product OtherTests", calls)

    def test_suites_only_unknown_target_dir_falls_back_to_build_tests(self):
        status, verdict, rows, calls = run_fleet_swift_suites(
            build_exit=0,
            extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_TARGETS": "NonexistentTests",
                       "SWIFT_PRIORITY_FILTER": self.PRIORITY},
            test_dirs=("BrowserTests",),
        )
        self.assertEqual((status, verdict), (0, "verdict=pass"))
        self.assertNotIn("--test-product", calls)
        self.assertIn("-debug-info-format none", calls)


class FullCIPriorityRouting(unittest.TestCase):
    def test_full_ci_preserves_ordinary_priority_without_narrowing_full_coverage(self):
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import cmux_next_route as routing

        for suites in ({"AgentChatJumpTests", "LaunchCleanupTests"}, set()):
            with self.subTest(suites=suites):
                ordinary = routing.Route(native=True, priority_suites=suites)
                full = routing.Route()
                full.everything("full-ci")
                with patch.object(routing, "path_route", return_value=ordinary) as route:
                    routing.full_ci_app_compile(
                        ROOT, "pull_request", ["changed.swift"], {"full-ci"}, None, None, full)
                route.assert_called_once_with(ROOT, "pull_request", ["changed.swift"], set(), None, None)
                self.assertEqual(full.priority_suites, suites)
                self.assertEqual(routing.swift_priority_filter(full),
                                 r".*(AgentChatJumpTests|LaunchCleanupTests)\." if suites else "")
                self.assertTrue(full.full and full.swift and full.native and full.mac_release)
                self.assertEqual(routing.swift_filter(full), "")
                self.assertEqual(routing.outputs(full)["swift_targets"], "all")
                self.assertIsNot(full.priority_suites, ordinary.priority_suites)


class PrioritySuiteLookup(unittest.TestCase):
    def test_multi_file_selection_walks_each_target_at_most_once(self):
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import cmux_next_route as routing

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            targets = {}
            for target in ("OneTests", "TwoTests", "Unrelated"):
                kind = "regular" if target == "Unrelated" else "test"
                prefix = f"{routing.PACKAGE}Tests/{target}"
                targets[target] = {"kind": kind, "path": prefix}
                (root / prefix / "Nested").mkdir(parents=True)
            one = root / targets["OneTests"]["path"]
            two = root / targets["TwoTests"]["path"]
            unrelated = root / targets["Unrelated"]["path"]
            for path in (one / "AlphaTests.swift", one / "Nested/BetaTests.swift",
                         two / "Nested/BetaTests.swift", two / "CLISurfaceParityTests.swift",
                         unrelated / "MissingTests.swift"):
                path.touch()
            graph = {"targets": targets}
            changed = [routing.PACKAGE + "Sources/" + name for name in
                       ("Alpha.swift", "AlphaTests.swift", "Beta.swift", "Missing.swift",
                        "CLISurfaceParityTests.swift", "NotSwift.md")]
            changed.append("Other/OutsideTests.swift")
            calls = []
            original = Path.rglob

            def count_walk(directory, pattern, *args, **kwargs):
                calls.append((directory, pattern))
                return original(directory, pattern, *args, **kwargs)

            with patch.object(Path, "rglob", count_walk):
                self.assertEqual(routing.priority_suites(root, graph, changed), {"AlphaTests", "BetaTests"})
                self.assertEqual(calls, [(one, "*.swift"), (two, "*.swift")])
                calls.clear()
                self.assertEqual(routing.priority_suites(root, graph, [changed[0], changed[1]]), {"AlphaTests"})
                self.assertEqual(calls, [])
                self.assertEqual(routing.priority_suites(root, graph, ["Other/OutsideTests.swift"]), set())
                self.assertEqual(calls, [])



if __name__ == "__main__":
    unittest.main()
