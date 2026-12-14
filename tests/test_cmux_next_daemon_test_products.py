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

import re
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
        self.assertRegex(self.block, r'CMUX_NEXT_FOLD_GENERATED" == true \]\]; then\n[^\n]*-- swift build --build-tests\n\s+else',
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


if __name__ == "__main__":
    unittest.main()
