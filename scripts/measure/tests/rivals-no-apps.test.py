#!/usr/bin/env python3
"""The rivals.sh run and report commands with missing bundles, without a Mac or app launches."""

import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "perf-bench"))
import rivals


class RivalsExit(unittest.TestCase):
    def run_and_report(self, apps, *, available=False, gui=True, idle=True, partial=False, soak=None):
        def session(run, app, round_no, purge):
            run.record(app.name, round_no, "fresh-window", 123)
            if idle:
                run.record(app.name, round_no, "soak-memory-start", 456)
                if not partial:
                    run.completed_soaks.add((app.name, round_no))

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            args = ["rivals.py", "run", "--out", tmp, "--work", tmp, "--cache", tmp, "--apps", apps]
            if soak is not None:
                args.extend(["--soak", str(soak)])
            if available:
                args.extend(["--app", f"cmux={tmp}"])
            xbench = Mock()
            xbench.Run.machine.return_value = {}
            xbench.bundle_version.return_value = xbench.team_id.return_value = "fixture"
            xbench.can_launch_apps.return_value = gui
            with patch.dict(sys.modules, xbench=xbench), patch.object(sys, "argv", args), \
                    patch.object(rivals.platform, "system", return_value="Darwin"), \
                    patch.object(rivals, "can_purge", return_value=False), \
                    patch.object(rivals.atexit, "register"), patch.object(rivals.subprocess, "Popen"), \
                    patch.object(rivals.Run, "session", session):
                try:
                    status = rivals.main()
                except SystemExit as exc:
                    status = exc.code
            self.assertEqual(rivals.report(tmp, root / "RIVALS.md", root / "results.json"), 0)
            result = json.loads((root / "results.json").read_text())
            print(f"apps={apps} status={status} rows={result['rows']} errors={result['errors']}")
            return status, result, (root / "RIVALS.md").read_text()

    def test_missing_only_app_fails_but_preserves_diagnostic_report(self):
        status, result, text = self.run_and_report("cmux")
        self.assertEqual(status, 1)
        self.assertEqual(result["apps"], {})
        self.assertEqual(result["rows"], {})
        self.assertEqual(result["errors"][0]["note"], "no bundle on this host")
        self.assertIn("no bundle on this host", text)

    def test_missing_rival_does_not_invalidate_available_app(self):
        status, result, _ = self.run_and_report("zed,cmux", available=True)
        self.assertEqual(status, 0)
        self.assertEqual(result["rows"]["fresh-window"]["cmux"]["median"], 123)
        self.assertEqual(result["errors"][0]["browser"], "zed")

    def test_no_gui_with_available_app_keeps_its_distinct_status(self):
        status, _, _ = self.run_and_report("cmux", available=True, gui=False)
        self.assertEqual(status, 3)

    def test_missing_idle_series_fails_but_preserves_launch_report(self):
        status, result, text = self.run_and_report("cmux", available=True, idle=False)
        self.assertEqual(status, 1)
        self.assertEqual(result["rows"]["fresh-window"]["cmux"]["median"], 123)
        self.assertEqual(result["rows"].get("soak-memory-start"), None)
        self.assertIn("no complete idle soak was recorded", text)

    def test_partial_idle_series_does_not_count_as_complete(self):
        status, result, text = self.run_and_report("cmux", available=True, partial=True)
        self.assertEqual(status, 1)
        self.assertEqual(result["rows"]["soak-memory-start"]["cmux"]["median"], 456)
        self.assertIn("no complete idle soak was recorded", text)

    def test_zero_soak_keeps_launch_only_run_successful(self):
        status, result, _ = self.run_and_report("cmux", available=True, idle=False, soak=0)
        self.assertEqual(status, 0)
        self.assertEqual(result["rows"]["fresh-window"]["cmux"]["median"], 123)


if __name__ == "__main__":
    unittest.main()
