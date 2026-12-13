"""build-xcframework.sh's Xcode when no DEVELOPER_DIR is set (hermetic).

2026-12-03: an unpinned fleet step's FFI build fell back to /Applications/Xcode.app, which is gone on some fleet Macs
(ultra2, step a1cfd4de: "xcrun: error: missing DEVELOPER_DIR path") and an older Xcode on others, while
cmux-next-ios-sim.sh builds the app with the scripts/ci/xcode-pins.txt Xcode. The FFI build now picks the same one.
"""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/rust/scripts/build-xcframework.sh"


def block():
    text = SCRIPT.read_text()
    start = text.index("# --- xcode default")
    return text[start:text.index("# --- end xcode default", start)]


class XcodeDefaultTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="cmux-ffi-xcode-")
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.apps = self.tmp / "Applications"
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.mobile = self.tmp / "repo" / "cmux-next-ios"
        self.mobile.mkdir(parents=True)
        (self.tmp / "repo" / "scripts" / "ci").mkdir(parents=True)
        (self.tmp / "repo" / "scripts" / "ci" / "xcode-pins.txt").write_text("# macOS  Xcode\n15 26.3\n27 27.2\n")
        self.tool("sw_vers", "echo 27.0.1")
        self.select("")

    def tool(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o755)

    def select(self, path):
        self.tool("xcode-select", f"echo {path}" if path else "exit 1")

    def app(self, name):
        dev = self.apps / name / "Contents" / "Developer"
        dev.mkdir(parents=True)
        return str(dev)

    def chosen(self, env_dir=None):
        script = f'set -euo pipefail\ncmux_mobile_dir="{self.mobile}"\nxcode_apps="{self.apps}"\n' + block() + 'echo "$DEVELOPER_DIR"\n'
        env = {"PATH": f"{self.bin}:/usr/bin:/bin"}
        if env_dir is not None:
            env["DEVELOPER_DIR"] = env_dir
        out = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, check=True)
        return out.stdout.strip()

    def test_the_pinned_xcode_for_this_macos_wins_over_the_selected_one(self):
        pinned = self.app("Xcode_27.2.app")
        self.select(self.app("Xcode_26.6.app"))
        self.assertEqual(self.chosen(), pinned)

    def test_the_selected_xcode_when_the_pin_is_not_installed(self):
        selected = self.app("Xcode_26.6.app")
        self.select(selected)
        self.assertEqual(self.chosen(), selected)

    def test_command_line_tools_are_never_chosen(self):
        clt = self.tmp / "Library" / "Developer" / "CommandLineTools"
        clt.mkdir(parents=True)
        self.select(str(clt))
        self.assertEqual(self.chosen(), str(self.apps / "Xcode.app" / "Contents" / "Developer"))

    def test_a_macos_with_no_pin_row_uses_the_selected_xcode(self):
        self.tool("sw_vers", "echo 26.6")
        self.app("Xcode_27.2.app")
        selected = self.app("Xcode.app")
        self.select(selected)
        self.assertEqual(self.chosen(), selected)

    def test_failed_version_probe_uses_the_selected_xcode(self):
        self.tool("sw_vers", "exit 127")
        selected = self.app("Xcode_26.6.app")
        self.select(selected)
        self.assertEqual(self.chosen(), selected)

    def test_both_probes_failing_use_the_default_xcode(self):
        self.tool("sw_vers", "exit 127")
        self.select("")
        self.assertEqual(self.chosen(), str(self.apps / "Xcode.app" / "Contents" / "Developer"))

    def test_a_developer_dir_the_caller_set_is_kept(self):
        self.app("Xcode_27.2.app")
        self.assertEqual(self.chosen("/somewhere/Developer"), "/somewhere/Developer")


if __name__ == "__main__":
    unittest.main()
