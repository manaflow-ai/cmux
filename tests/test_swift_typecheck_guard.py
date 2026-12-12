import subprocess
import tempfile
import unittest
from pathlib import Path

from scripts.ci.swift_typecheck_guard import parse


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/swift_typecheck_guard.py"


class SwiftTypecheckGuardTests(unittest.TestCase):
    def test_parser_sorts_function_and_expression_records(self) -> None:
        records = parse([
            "4.20ms /repo/Foo.swift:2:3 getter Foo.value",
            "noise from xcodebuild",
            "105.75ms\t/repo/Bar.swift:9:5 closure expression",
        ])
        self.assertEqual([record.milliseconds for record in records], [105.75, 4.2])
        self.assertIn("Bar.swift", records[0].detail)

    def test_guard_prints_top_entries_and_fails_over_budget(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "build.log"
            log.write_text("12.0ms A.swift:1:1 f()\n101.0ms B.swift:2:1 g()\n")
            result = subprocess.run(
                [str(SCRIPT), str(log), "--threshold-ms", "100", "--top", "1"],
                text=True,
                capture_output=True,
            )
        self.assertEqual(result.returncode, 1)
        self.assertIn("101.00 ms", result.stdout)
        self.assertNotIn("12.00 ms", result.stdout)
        self.assertIn("exceeded 100 ms", result.stderr)

    def test_guard_rejects_a_log_without_measurements(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "build.log"
            log.write_text("BUILD SUCCEEDED\n")
            result = subprocess.run([str(SCRIPT), str(log)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("no Swift type-check timing records", result.stderr)


if __name__ == "__main__":
    unittest.main()
