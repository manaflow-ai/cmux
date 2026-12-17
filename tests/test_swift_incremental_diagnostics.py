#!/usr/bin/env python3
from __future__ import annotations

import importlib.util
import os
import subprocess
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/swift_incremental_diagnostics.py"
RELOAD = ROOT / "scripts/reload.sh"

spec = importlib.util.spec_from_file_location("swift_incremental_diagnostics", SCRIPT)
diagnostics = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(diagnostics)


SAMPLE = """Queuing Sources/Foo.swift (initial)
Queuing because of dependencies discovered later: {compile: Bar.o <= Sources/Bar.swift}
Scheduling invalidated {compile: Baz.o <= Sources/Baz.swift}
Incremental compilation has been disabled, because different arguments were passed to the compiler.
Failed to read some dependencies source; compiling everything Sources/Broken.swift
Queuing Sources/Bar.swift because of dependencies discovered later
"""


class SwiftIncrementalDiagnosticsTests(unittest.TestCase):
    def test_parser_keeps_incremental_categories_distinct(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "reload.log"
            path.write_text(SAMPLE)
            receipt = diagnostics.parse_log(path)

        self.assertEqual(receipt["initial_files"], ["Sources/Foo.swift"])
        self.assertEqual(receipt["dependency_cascade_files"], ["Sources/Bar.swift"])
        self.assertEqual(receipt["scheduled_invalidated_files"], ["Sources/Baz.swift"])
        self.assertEqual(len(receipt["incremental_disabled_reasons"]), 1)
        self.assertEqual(len(receipt["dependency_read_failures"]), 1)
        self.assertEqual(receipt["counts"]["diagnostic_evidence_lines"], 6)

    def test_swift_file_extraction_handles_driver_job_notation(self):
        self.assertEqual(
            diagnostics.swift_file_from_line(
                "Queuing because of dependencies discovered later: "
                "{compile: /tmp/Bar.o <= Sources/Mobile/Bar.swift}"
            ),
            "Sources/Mobile/Bar.swift",
        )
        self.assertIsNone(diagnostics.swift_file_from_line("Scheduling invalidated"))

    def test_reload_diagnostics_are_opt_in_and_use_documented_driver_flags(self):
        reload_source = RELOAD.read_text()
        enabled_guard = 'if [[ "${CMUX_SWIFT_INCREMENTAL_DIAGNOSTICS:-0}" == "1" ]]; then'
        enabled_block = reload_source.split(enabled_guard, 1)[1].split("\nelse\n", 1)[0]
        self.assertIn("SWIFT_INCREMENTAL_DIAGNOSTICS_EFFECTIVE=1", enabled_block)
        self.assertIn("-driver-show-incremental", enabled_block)
        self.assertIn("-driver-show-job-lifecycle", enabled_block)
        self.assertIn("-driver-time-compilation", enabled_block)
        self.assertIn("XCODEBUILD_ARGS+=(-showBuildTimingSummary)", enabled_block)

        parser_guard = 'if [[ "${SWIFT_INCREMENTAL_DIAGNOSTICS_EFFECTIVE:-0}" -eq 1 ]]; then'
        parser_offset = reload_source.index(parser_guard)
        parser_block = reload_source[parser_offset:].split("\nfi\n", 1)[0]
        self.assertIn(
            'python3 "$SCRIPT_DIR/ci/swift_incremental_diagnostics.py"',
            parser_block,
        )
        self.assertLess(reload_source.index("XCODEBUILD_OUTPUT_VALID=1"), parser_offset)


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
