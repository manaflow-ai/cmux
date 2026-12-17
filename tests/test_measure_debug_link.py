"""Exercise the Swift edit comparison without a Mac or a real build."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
LOOP = ROOT / "scripts/measure/dev-loop/debug_link.sh"
TITLE = Path("Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Text/TitleRoll.swift")


class DebugLink(unittest.TestCase):
    def test_compare_without_changing_build_settings(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / TITLE
            source.parent.mkdir(parents=True)
            source.write_text("private static func blur() { f([kCIInputRadiusKey: 0]) }\n")
            original = source.read_bytes()
            reload = root / "scripts/reload.sh"
            reload.parent.mkdir()
            reload.write_text("""#!/bin/bash
set -eu
[[ -z "$CMUX_RELOAD_SWIFT_FLAGS$CMUX_RELOAD_XCODEBUILD_FLAGS$CMUX_RELOAD_XCODEBUILD_SETTINGS" ]] || exit 7
cp "TITLE" "out/$(wc -l < out/debug_link.rows | tr -d ' ').swift"
""".replace("TITLE", str(TITLE)))
            reload.chmod(0o755)
            result = subprocess.run(["bash", str(LOOP), "out", "2"], cwd=root,
                                    env=dict(os.environ, DLC_LINK_COMPARE_EDITS="1"),
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(source.read_bytes(), original)
            rows = (root / "out/debug_link.rows").read_text().splitlines()
            edits = {(arm, label): (root / "out" / f"{i}.swift").read_bytes()
                     for i, row in enumerate(rows) for arm, label in [row.split("\t")[:2]]}
            self.assertIn(b"private let dlcDebugLinkEdit1", edits["base", "edit1"])
            self.assertEqual(edits["body", "noop"], original)
            for i in (1, 2):
                self.assertEqual(edits["body", f"edit{i}"], original.replace(b": 0", f": {i}".encode()))

    def test_driver_evidence_is_separate_from_task_headers(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "build.log"
            log.write_text("""SwiftCompile normal arm64 view.swift (in target 'View' from project 'UI')
remark: Incremental compilation: Incremental imports are disabled: Invalidating all nodes in changed: CmuxNextDesign.swiftmodule
remark: Incremental compilation: No fingerprint in swiftmodule: Invalidating all nodes in changed: Other.swiftmodule
remark: Incremental compilation: Invalidated externally; will queue View.swift
remark: Incremental compilation has been disabled: different arguments
""")
            result = subprocess.run(["python3", str(LOOP.with_suffix("") / "cascade.py"), "tasks", str(log)],
                                    check=True, capture_output=True, text=True)
            self.assertIn("SwiftCompile 1 tasks in 1 targets", result.stdout)
            self.assertIn("imports disabled=1", result.stdout)
            self.assertIn("no fingerprint=1", result.stdout)
            self.assertIn("externally queued=1", result.stdout)
            self.assertIn("driver disabled=1", result.stdout)
            self.assertIn("CmuxNextDesign.swiftmodule", result.stdout)

    def test_absent_diagnostics_are_explicit(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "build.log"
            log.write_text("** BUILD SUCCEEDED **\n")
            result = subprocess.run(["python3", str(LOOP.with_suffix("") / "cascade.py"), "tasks", str(log)],
                                    check=True, capture_output=True, text=True)
            self.assertIn("no matching remarks", result.stdout)
            self.assertNotIn("design invalidation:", result.stdout)


if __name__ == "__main__":
    unittest.main()
