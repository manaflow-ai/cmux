"""A verbose invocation should cost a line scan, never a path search per argument."""
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "swift_incremental_diagnostics.py"
spec = importlib.util.spec_from_file_location("diagnostics", SCRIPT)
diagnostics = importlib.util.module_from_spec(spec)
spec.loader.exec_module(diagnostics)


class ScanTests(unittest.TestCase):
    def test_ignore_full_command_lines_before_path_extraction(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "build.log"
            path.write_text("swift-frontend -c " + "A.swift " * 8000 + "\nSwiftCompile normal A.swift\n")
            with patch.object(diagnostics, "swift_file_from_line", return_value=None) as extract:
                receipt = diagnostics.parse_log(path)
            self.assertEqual(extract.call_count, 0)
            self.assertEqual(receipt["counts"]["diagnostic_evidence_lines"], 0)

    def test_colored_and_wrapped_markers_still_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "build.log"
            path.write_text(
                "  Queu\x1b[32ming\tFirst.swift (initial)\n"
                "remark: Scheduling\tinvalidated A.swift B.swift\n"
                "remark: because   of dependencies discovered later: C.swift\n"
                "Incre\x1b[0mmental compilation has been disabled: stale\n"
                "Failed to read some dependencies source; compiling everything\n"
            )
            receipt = diagnostics.parse_log(path)
            self.assertEqual(receipt["counts"]["diagnostic_evidence_lines"], 5)
            self.assertEqual(receipt["initial_files"], ["First.swift"])
            self.assertEqual(receipt["scheduled_invalidated_files"], ["B.swift"])
            self.assertEqual(receipt["dependency_cascade_files"], ["C.swift"])


if __name__ == "__main__":
    unittest.main()
