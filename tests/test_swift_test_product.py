#!/usr/bin/env python3
"""A suite run starts its own target's test bundle, never all of the package's (scripts/ci/swift_test_product.py)."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import swift_test_product  # noqa: E402

HEAVY = "swift-test-run-main-thread-heavy-suites-in-their-own-process.sh"


def package(root: Path, sources: dict[str, str], built=None) -> Path:
    for target, text in sources.items():
        (root / "Tests" / target).mkdir(parents=True)
        (root / "Tests" / target / "Some.swift").write_text(text)
    for target in sources if built is None else built:
        (root / swift_test_product.PRODUCTS / f"{target}.xctest").mkdir(parents=True)
    return root


class ProductOfAFilter(unittest.TestCase):
    SOURCES = {"CmuxNextAppTests": "struct RowTests {}\nstruct SharedTests {}",
               "CmuxNextTabsTests": "struct TabTests {}\nstruct MySharedTestsToo {}"}

    def of(self, wanted, sources=None, built=None):
        with tempfile.TemporaryDirectory() as root:
            return swift_test_product.product_of(package(Path(root), sources or self.SOURCES, built), wanted)

    def test_a_filter_that_names_its_target(self):
        for wanted in ("CmuxNextAppTests", "CmuxNextAppTests.RowTests", "CmuxNextAppTests.RowTests/aRow",
                       r"^CmuxNextAppTests\.RowTests/"):
            self.assertEqual(self.of(wanted), "CmuxNextAppTests", wanted)

    def test_a_bare_suite_name_only_one_targets_sources_hold(self):
        self.assertEqual(self.of("RowTests"), "CmuxNextAppTests")
        self.assertEqual(self.of("TabTests/aTab"), "CmuxNextTabsTests")

    def test_a_comment_line_in_another_target_is_no_second_match(self):
        tabs = self.SOURCES["CmuxNextTabsTests"]
        for comment in ("/// RowTests drive the store end to end.", "    // see `RowTests`"):
            sources = {**self.SOURCES, "CmuxNextTabsTests": f"{comment}\n{tabs}"}
            self.assertEqual(self.of("RowTests", sources), "CmuxNextAppTests", comment)
        self.assertIsNone(self.of("RowTests", {**self.SOURCES, "CmuxNextTabsTests": "let a = RowTests.run() // a"}))

    def test_a_name_two_targets_could_match_runs_every_bundle(self):
        self.assertIsNone(self.of("SharedTests"))  # the filter is unanchored: it matches MySharedTestsToo as well
        self.assertIsNone(self.of("CmuxNext"))
        self.assertIsNone(self.of("AppTests"))
        self.assertIsNone(self.of("CmuxNextAppTests", {**self.SOURCES, "MyCmuxNextAppTests": ""}))

    def test_an_unknown_name_a_regex_or_an_unbuilt_product_runs_every_bundle(self):
        self.assertIsNone(self.of("NoSuchTests"))
        self.assertIsNone(self.of("(RowTests|TabTests)"))
        self.assertIsNone(self.of("CmuxNextAppTests.RowTests", built=["CmuxNextTabsTests"]))


class EveryOneSuiteRunNamesItsProduct(unittest.TestCase):
    def run_heavy(self, root: Path, output: str):
        steps, tools = root / "scripts/ci/cmux-next-steps", root / "scripts/cmux-next"
        steps.mkdir(parents=True), tools.mkdir(parents=True)
        for name in ("job_deadline.sh", "swift_test_product.py"):
            (root / "scripts/ci" / name).write_bytes((ROOT / "scripts/ci" / name).read_bytes())
        (steps / HEAVY).write_bytes((ROOT / "scripts/ci/cmux-next-steps" / HEAVY).read_bytes())
        (tools / "main-thread-heavy-suites.py").write_text(
            "print('CmuxNextAppTests.RowTests 600 300')\nprint('CmuxNextTabsTests.TabTests 600 300')\n")
        sampler = tools / "swift-test-with-hang-sampler.sh"
        sampler.write_text('#!/bin/bash\necho "ran: $*"\n' + output + "\n")
        sampler.chmod(0o755)
        where = package(root / "Packages/macOS/CmuxNext", ProductOfAFilter.SOURCES, built=["CmuxNextAppTests"])
        env = {key: value for key, value in os.environ.items() if key != "JOB_END_EPOCH"}
        return subprocess.run(["bash", "-e", str(steps / HEAVY)], cwd=where, env={**env, "SWIFT_TARGETS": "all"},
                             capture_output=True, text=True, timeout=60)

    def test_the_main_thread_heavy_step(self):
        with tempfile.TemporaryDirectory() as tmp:
            ran = self.run_heavy(Path(tmp), "echo '✔ Test run with 3 tests in 1 suite passed after 1 seconds.'")
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertEqual([line for line in ran.stdout.splitlines() if line.startswith("ran: ")], [
            r"ran: --skip-build --no-parallel --test-product CmuxNextAppTests --filter CmuxNextAppTests\.RowTests\b",
            r"ran: --skip-build --no-parallel --filter CmuxNextTabsTests\.TabTests\b"])

    def test_a_heavy_suite_that_ran_no_test_is_red(self):
        """`swift test` ends with 0 when its filter matches nothing (a wrong bundle, a renamed suite)."""
        for summary, code in (("✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.", 1),
                              ("✔ Test run with 3 tests in 1 suite passed after 0.001 seconds.", 0),
                              ("Executed 2 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds", 0)):
            with self.subTest(summary), tempfile.TemporaryDirectory() as tmp:
                ran = self.run_heavy(Path(tmp), f"echo '{summary}'")
                self.assertEqual(ran.returncode, code, ran.stdout + ran.stderr)
                self.assertEqual("::error title=main-thread-heavy suite ran no test::CmuxNextAppTests.RowTests" in ran.stdout,
                                 code == 1, ran.stdout)

    def test_a_red_heavy_suite_is_red_though_its_output_is_copied(self):
        with tempfile.TemporaryDirectory() as tmp:
            ran = self.run_heavy(Path(tmp), "echo '✘ Test run with 3 tests in 1 suite failed after 1 seconds.'; exit 1")
        self.assertEqual(ran.returncode, 1)
        self.assertIn("::error title=main-thread-heavy suite red::CmuxNextAppTests.RowTests", ran.stdout)
        self.assertNotIn("ran no test", ran.stdout)

    def test_the_package_suite_lane(self):
        text = (ROOT / "scripts/ci/package-test-lane.sh").read_text(encoding="utf-8")
        self.assertIn('--skip-build ${product[@]+"${product[@]}"} --filter "$(swift_filter "$filter")"', text)


if __name__ == "__main__":
    unittest.main()
