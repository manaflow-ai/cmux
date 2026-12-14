#!/usr/bin/env python3
"""Give the perf ledger's freshness invariant a focused Linux guard lane.

The existing oracle in scripts/cmux-next/tests/test_perf_cron.py exercises
scripts/cmux-next/perf-cron.py without running a benchmark or contacting a fleet.
Run only that named case, rather than importing its fixture environment into
this process or adding the entire manual suite to every change.
"""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SUITE = ROOT / "scripts/cmux-next/tests/test_perf_cron.py"
CASE = "test_perf_cron.FinishTests.test_an_open_regression_keeps_its_newest_reading_beside_first_bad"
CHILD = """\
import sys
import unittest
sys.path.insert(0, sys.argv[1])
suite = unittest.defaultTestLoader.loadTestsFromName(sys.argv[2])
result = unittest.TextTestRunner(verbosity=2).run(suite)
complete = (result.testsRun == 1 and result.wasSuccessful()
            and not result.skipped and not result.expectedFailures)
sys.exit(0 if complete else 1)
"""


def run_case(directory, case):
    return subprocess.run([sys.executable, "-I", "-B", "-c", CHILD, str(directory), case],
                          cwd=directory, capture_output=True, text=True, timeout=30)


class PerfCronFreshnessGuard(unittest.TestCase):
    def test_existing_freshness_oracle(self):
        result = run_case(SUITE.parent, CASE)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_runner_requires_one_executed_passing_test(self):
        with tempfile.TemporaryDirectory(prefix="perf-freshness-fixture-") as directory:
            root = Path(directory)
            (root / "fixture.py").write_text(
                "import unittest\n"
                "class Cases(unittest.TestCase):\n"
                "    def test_pass(self): pass\n"
                "    def test_fail(self): self.fail('fixture')\n"
                "    @unittest.skip('fixture')\n"
                "    def test_skip(self): pass\n"
                "    @unittest.expectedFailure\n"
                "    def test_expected_failure(self): self.fail('fixture')\n",
                encoding="utf-8",
            )
            for name, expected in (("test_pass", 0), ("test_fail", 1), ("test_skip", 1),
                                   ("test_expected_failure", 1), ("test_missing", 1)):
                with self.subTest(name=name):
                    result = run_case(root, "fixture.Cases." + name)
                    self.assertEqual(result.returncode, expected, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
