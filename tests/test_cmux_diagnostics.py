#!/usr/bin/env python3
"""Run the bundled diagnostics report against synthetic CLI and home fixtures."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "skills/cmux-diagnostics/scripts/cmux-diagnostics"
SECRET = "fixture-secret-never-in-report"

MOCK_CLI = '''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["CALLS"], "a") as log:
    log.write(json.dumps([sys.argv[0], *sys.argv[1:]]) + "\\n")
args = sys.argv[1:]
if args == ["--version"]:
    print("fixture NEXT")
elif args[:2] == ["settings", "validate"]:
    print(os.environ["SECRET"])
    sys.exit(int(os.environ.get("INVALID", "0")))
elif args == ["agent", "hook", "status"]:
    print("codex: installed")
else:
    print(os.environ["SECRET"])
'''


class DiagnosticsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "calls.jsonl"
        self.write_executable(self.bin / "cmux", MOCK_CLI)
        self.write_executable(self.bin / "uname", '#!/bin/sh\nprintf "%s\\n" "$PLATFORM"\n')

    @staticmethod
    def write_executable(path, text):
        path.write_text(text)
        path.chmod(0o755)

    def config(self, name):
        path = self.home / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(SECRET)
        return path

    def report(self, platform, **extra):
        env = {"HOME": str(self.home), "PATH": f"{self.bin}:/usr/bin:/bin",
               "PLATFORM": platform, "CALLS": str(self.log), "SECRET": SECRET, **extra}
        result = subprocess.run(["bash", str(SCRIPT)], env=env, cwd=self.home,
                                text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(SECRET, result.stdout + result.stderr)
        calls = [json.loads(line) for line in self.log.read_text().splitlines()]
        self.assertFalse(any(c[1:3] == ["settings", "get"] for c in calls))
        return result.stdout, calls

    def test_mac_uses_next_config_and_suppresses_validation_output(self):
        target = self.config(".config/cmux-next/cmux-next.json")
        self.config(".config/cmux/cmux.json")
        report, calls = self.report("Darwin", INVALID="1")
        self.assertIn("next_settings_file: present", report)
        self.assertIn("next_settings_validation: failed", report)
        self.assertIn([str(self.bin / "cmux"), "settings", "validate", str(target)], calls)
        self.assertIn([str(self.bin / "cmux"), "session", "list"], calls)
        self.assertEqual(target.read_text(), SECRET)

    def test_linux_uses_existing_next_path(self):
        target = self.config(".config/cmux/cmux-next.json")
        report, calls = self.report("Linux")
        self.assertIn("next_settings_validation: ok", report)
        self.assertIn([str(self.bin / "cmux"), "settings", "validate", str(target)], calls)

    def test_override_and_bundled_cli_take_precedence(self):
        target = self.config("tagged build/config.json")
        bundle = self.root / "bundled cmux"
        self.write_executable(bundle, MOCK_CLI)
        report, calls = self.report("Darwin", CMUX_NEXT_CONFIG_FILE="~/tagged build/config.json",
                                    CMUX_BUNDLED_CLI_PATH=str(bundle))
        self.assertIn("next_settings_source: override", report)
        self.assertIn("next_settings_validation: ok", report)
        self.assertTrue(all(c[0] == str(bundle) for c in calls))
        self.assertIn([str(bundle), "settings", "validate", str(target)], calls)
        self.assertEqual(sum(c[1:] == ["--version"] for c in calls), 1)

    def test_missing_mac_config_reports_legacy_without_migrating(self):
        old = self.config(".config/cmux/cmux-next.json")
        report, calls = self.report("Darwin")
        self.assertIn("next_settings_file: missing", report)
        self.assertIn("next_legacy_location: present", report)
        self.assertIn("next_settings_validation: skipped", report)
        self.assertFalse(any(c[1:3] == ["settings", "validate"] for c in calls))
        self.assertTrue(old.exists())
        self.assertFalse((self.home / ".config/cmux-next/cmux-next.json").exists())


if __name__ == "__main__":
    unittest.main()
