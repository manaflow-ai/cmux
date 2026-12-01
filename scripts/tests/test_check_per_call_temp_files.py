#!/usr/bin/env python3
"""check-per-call-temp-files.py: refuses a temp file per call or per child, keeps a reviewed allow."""
import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location("check", ROOT / "scripts/cmux-next/check-per-call-temp-files.py")
check = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check)


class PerCallTempFilesTests(unittest.TestCase):
    def findings(self, source):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root, "Pkg", "Sources", "Target")
            folder.mkdir(parents=True)
            (folder / "File.swift").write_text(source)
            return check.check([root])

    def test_mkstemp_per_call_is_refused(self):
        # The app's old per-child output (TempOutput) and per-Cloud-call output (CloudMachineIO).
        source = 'var t = Array((NSTemporaryDirectory() + "x.XXXXXX").utf8CString)\nlet fd = mkstemp(&t)\n'
        self.assertEqual(len(self.findings(source)), 1)

    def test_child_output_into_a_file_is_refused(self):
        self.assertEqual(len(self.findings("process.standardError = try FileHandle(forWritingTo: errors)\n")), 1)

    def test_a_pipe_passes(self):
        self.assertEqual(self.findings("let output = try PipeOutput()\nprocess.standardOutput = output.writer\n"), [])

    def test_a_reviewed_allow_passes(self):
        self.assertEqual(self.findings("// temp-file-allow: once per person action\nlet fd = mkstemp(&t)\n"), [])

    def test_the_tree_is_clean(self):
        self.assertEqual(check.check([str(ROOT / "Packages" / "macOS")]), [])


if __name__ == "__main__":
    unittest.main()
