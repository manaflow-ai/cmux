#!/usr/bin/env python3
"""Exercise the installed diagnostics report with a fake CLI and isolated HOME."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "skills/cmux-diagnostics/scripts/cmux-diagnostics"


class DiagnosticsTests(unittest.TestCase):
    def report(self, system, files, override=None, validation_exit=0):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            home = root / "home"
            home.mkdir()
            for relative in files:
                path = home / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("private-fixture-content", encoding="utf-8")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            for name, body in {
                "uname": '#!/bin/sh\nprintf "%s\\n" "$TEST_PLATFORM"\n',
                "cmux": '''#!/bin/sh
printf '%s\\n' "$*" >> "$TEST_CALLS"
case "$1 $2" in
  '--version ') echo 'cmux fixture' ;;
  'app ping'|'app capabilities'|'session list'|'workspace list') echo 'private-fixture-content' ;;
  'agent hook') echo 'fixture: installed' ;;
  'settings validate')
    [ "$#" -eq 3 ] && [ -f "$3" ] || exit 2
    echo 'private-fixture-content' >&2
    exit "$TEST_VALIDATION_EXIT" ;;
  *) exit 2 ;;
esac
''',
            }.items():
                path = bin_dir / name
                path.write_text(body, encoding="utf-8")
                path.chmod(0o755)
            env = {key: value for key, value in os.environ.items() if not key.startswith("CMUX_")}
            calls = root / "calls"
            env.update(HOME=str(home), PATH=str(bin_dir) + os.pathsep + os.defpath,
                       TEST_CALLS=str(calls), TEST_PLATFORM=system,
                       TEST_VALIDATION_EXIT=str(validation_exit))
            if override is not None:
                env["CMUX_NEXT_CONFIG_FILE"] = override
            result = subprocess.run(["bash", str(SCRIPT)], env=env, cwd=home,
                                    capture_output=True, text=True, timeout=15, check=True)
            self.assertEqual(sorted(str(path.relative_to(home)) for path in home.rglob("*") if path.is_file()),
                             sorted(files))
            self.assertNotIn("private-fixture-content", result.stdout + result.stderr)
            self.assertNotIn("auto_resume_agent_sessions", result.stdout)
            self.assertNotIn("terminal.autoResumeAgentSessions", calls.read_text())
            return result.stdout, calls.read_text().splitlines(), str(home)

    def test_macos_default_and_daemon_checks(self):
        report, calls, home = self.report("Darwin", [
            ".config/cmux-next/cmux-next.json", ".config/cmux-next/keybindings.json",
        ])
        self.assertIn("next_settings_json: present", report)
        self.assertIn("next_keybindings_json: present", report)
        self.assertIn("next_settings_validate: ok", report)
        self.assertIn("cmux_daemon_session_list: ok", report)
        self.assertIn("cmux_daemon_workspace_list: ok", report)
        self.assertIn(f"settings validate {home}/.config/cmux-next/cmux-next.json", calls)

    def test_linux_default_and_missing_file(self):
        report, calls, home = self.report("Linux", [".config/cmux/cmux-next.json"])
        self.assertIn("next_settings_json: present", report)
        self.assertIn("next_keybindings_json: missing", report)
        self.assertIn(f"settings validate {home}/.config/cmux/cmux-next.json", calls)
        report, calls, _ = self.report("Linux", [".config/cmux/cmux.json"])
        self.assertIn("next_settings_json: missing", report)
        self.assertIn("next_settings_validate: skipped (no regular file)", report)
        self.assertFalse(any(call.startswith("settings validate") for call in calls))

    def test_macos_legacy_next_file_is_reported_without_migration(self):
        report, calls, _ = self.report("Darwin", [".config/cmux/cmux-next.json"])
        self.assertIn("legacy_next_settings_json: present", report)
        self.assertIn("next_settings_json: missing", report)
        self.assertIn("next_settings_validate: skipped (no regular file)", report)
        self.assertFalse(any(call.startswith("settings validate") for call in calls))

    def test_override_with_spaces_and_failed_validation(self):
        report, calls, home = self.report("Darwin", [
            "tagged copy/config.json", "tagged copy/keybindings.json",
        ], override="~/tagged copy/config.json", validation_exit=1)
        self.assertIn("next_settings_source: override", report)
        self.assertIn("next_settings_json: present", report)
        self.assertIn("next_keybindings_json: present", report)
        self.assertIn("next_settings_validate: failed", report)
        self.assertIn(f"settings validate {home}/tagged copy/config.json", calls)
        self.assertNotIn("tagged copy", report)


if __name__ == "__main__":
    unittest.main()
