#!/usr/bin/env python3
"""The cmux-next daemon tests build only the test products their suites run, and every suite is in one of them.

Swift Build (Xcode 27's default) links one statically linked .xctest per test target, so the job's
`swift build --build-tests` built every test target's bundle and filled the runner's disk to run suites from 3 of
them. The job now builds `CMUX_NEXT_DAEMON_TEST_PRODUCTS` with
`swift build --product` and runs each with `swift test --test-product` (without it, `--skip-build` wants every
target's bundle; with several, SwiftPM runs only the last). This test keeps that whole:

1. every `swift-test-with-hang-sampler.sh` run of the job names exactly one --test-product, and it is built;
2. every built product is a test target directory of the package;
3. every suite a run's filter names is declared in that run's product, so no suite drops out of the job.

Run: python3 -I tests/test_cmux_next_daemon_test_products.py
"""

from __future__ import annotations

import json
import re
import runpy
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"
TESTS = ROOT / "Packages/macOS/CmuxNext/Tests"
SAMPLER = "swift-test-with-hang-sampler.sh"


def job_block(text: str, job: str) -> str:
    start = text.index(f"\n  {job}:\n")
    nxt = re.search(r"\n  [A-Za-z0-9_-]+:\n", text[start + 1:])
    return text[start: start + 1 + nxt.start()] if nxt else text[start:]


def sampler_runs(block: str) -> list[str]:
    return [line.strip() for line in block.splitlines() if SAMPLER in line and "--skip-build" in line]


def flag_values(line: str, flag: str) -> list[str]:
    return [m.group(1) or m.group(2) for m in re.finditer(rf"{flag} (?:'([^']*)'|(\S+))", line)]


def suite_names(pattern: str) -> list[str]:
    # The filter alternatives that name a suite (`Name` or `^Module\\.`); a module prefix covers the whole product.
    names = []
    for alt in pattern.strip("^()").replace(")\\.", "").split("|"):
        alt = alt.strip("^()").removesuffix("\\.")
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", alt):
            names.append(alt)
    return names


def declared_in(target: str, suite: str) -> bool:
    if suite == target:
        return True
    decl = re.compile(rf"\b(?:struct|class|final class|actor|enum|extension)\s+{re.escape(suite)}\b")
    return any(decl.search(f.read_text(errors="replace")) for f in (TESTS / target).rglob("*.swift"))


class DaemonTestProducts(unittest.TestCase):
    def setUp(self) -> None:
        self.block = job_block(WORKFLOW.read_text(), "daemon-test")
        m = re.search(r"^\s+CMUX_NEXT_DAEMON_TEST_PRODUCTS: (.+)$", self.block, re.M)
        self.assertIsNotNone(m, "daemon-test sets no CMUX_NEXT_DAEMON_TEST_PRODUCTS: it builds every test target")
        self.products = m.group(1).split()

    def test_build_names_products_not_every_test(self) -> None:
        self.assertIn('--product "$product"', self.block)
        self.assertRegex(self.block, r'CMUX_NEXT_FOLD_GENERATED" == true \]\]; then\n[^\n]*-- swift build --build-tests(?: \|\| exit)?\n\s+else',
                         "--build-tests only for the folded generated-files checks")

    def test_every_run_names_one_built_product(self) -> None:
        runs = sampler_runs(self.block)
        self.assertGreaterEqual(len(runs), 2)
        for run in runs:
            products = flag_values(run, "--test-product")
            self.assertEqual(len(products), 1, f"one --test-product per run (SwiftPM runs only the last): {run}")
            self.assertIn(products[0], self.products, f"{products[0]} is run but not built")

    @unittest.skipUnless(TESTS.is_dir(), "a sparse checkout without Packages/macOS/CmuxNext/Tests")
    def test_products_are_test_targets(self) -> None:
        for product in self.products:
            self.assertTrue((TESTS / product).is_dir(), f"{product} is not a test target of CmuxNext")

    @unittest.skipUnless(TESTS.is_dir(), "a sparse checkout without Packages/macOS/CmuxNext/Tests")
    def test_every_filtered_suite_is_in_its_product(self) -> None:
        for run in sampler_runs(self.block):
            product = flag_values(run, "--test-product")[0]
            for pattern in flag_values(run, "--filter"):
                names = suite_names(pattern)
                self.assertTrue(names, f"no suite read from filter {pattern!r}")
                for name in names:
                    self.assertTrue(declared_in(product, name), f"suite {name} is not in {product}: it would not run")

    def test_suite_names_reads_module_prefix_and_names(self) -> None:
        self.assertEqual(suite_names("^CmuxNextDaemonTests\\."), ["CmuxNextDaemonTests"])
        self.assertEqual(suite_names("FirstLaunchTests|MarkdownPageFindTests"), ["FirstLaunchTests", "MarkdownPageFindTests"])


class DaemonAppSubset(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tool = runpy.run_path(str(ROOT / "scripts/cmux-next/compare-daemon-app.py"))

    @unittest.skipUnless(TESTS.is_dir(), "needs the App sources")
    def test_filter_includes_extensions_and_parameterized_rows(self):
        folder = TESTS / "CmuxNextAppTests"
        manifest = (TESTS.parent / "Package.swift").read_text().split('Context.environment["CMUX_DAEMON_APP_SUBSET"]')[-1]
        selected = re.findall(r'^        "([^"]+\.swift)",$', manifest, re.M)
        suites = self.tool["selection"]().split("|")
        expected = self.tool["inventory"](folder, suites, selected)
        self.assertEqual((len(selected), len(suites), len(expected["methods"]), len(expected["cases"])), (17, 6, 52, 13))
        self.assertIn("PinnedPageTests.swift", selected)  # AppTestDaemonOwner
        selected.remove("ClassicUpgradeContinuityTests.swift")
        with self.assertRaisesRegex(ValueError, "missing source"):
            self.tool["inventory"](folder, suites, selected)

    def test_only_a_complete_matching_run_is_comparable(self):
        expected = {"methods": {"f(_:)": "Suite"}, "cases": [["Suite/f(_:)", "true"]]}
        method = "Module.Suite/f(_:)/Suite.swift:3:6"
        suite = "Module.Suite"
        case = {"displayName": "true"}

        def event(kind, name="", **fields):
            return json.dumps({"version": 0, "kind": "event", "payload": {
                "kind": kind, "testID": name, "messages": [{"symbol": "pass"}], **fields}})

        events = [event("runStarted"), event("testStarted", suite), event("testStarted", method),
                  event("testCaseStarted", method, _testCase=case), event("testCaseEnded", method, _testCase=case),
                  event("testEnded", method), event("testEnded", suite), event("runEnded")]
        verify = self.tool["verify"]
        verdict = verify(events, expected, "Module")
        for bad in (events[:-1], events + events, events[:3] + events[5:],
                    events[:2] + [event("testSkipped", method)] + events[3:],
                    [e.replace("true", "false") for e in events],
                    [e.replace("pass", "fail") for e in events]):
            with self.assertRaises(ValueError):
                verify(bad, expected, "Module")
        compare = self.tool["compare"]
        control, subset = [
            dict(arm=arm, product=product, inputs={"head": "a"}, phase="complete", exit=0,
                 verdict=verdict, build_seconds=1, test_seconds=2)
            for arm, product in self.tool["PRODUCT"].items()]
        self.assertEqual(compare(control, subset), [(1, 2), (1, 2)])
        for difference in (dict(exit=1), dict(phase="building"), dict(inputs={"head": "b"}),
                           dict(verdict=dict(verdict, issues=["new"]))):
            with self.assertRaises(ValueError):
                compare(dict(control, **difference), subset)


if __name__ == "__main__":
    unittest.main()
