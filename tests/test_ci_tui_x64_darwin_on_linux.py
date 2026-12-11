"""The main-push cmux-tui artifacts build x86_64-apple-darwin on Linux, not on a Mac.

Leo: "i thought we were already skipping intel". The Intel binaries still ship
(stable's universal client, Intel machine installs), so the leg moves to a Linux
runner and links through scripts/ci/macos-cross.sh instead of being dropped.
"""
from __future__ import annotations

import subprocess
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"


def load(name: str) -> dict:
    return yaml.safe_load((WORKFLOWS / name).read_text())


class X64DarwinOnLinux(unittest.TestCase):
    def test_artifacts_ask_for_the_linux_leg(self) -> None:
        build = load("cmux-tui-artifacts.yml")["jobs"]["build"]
        self.assertEqual(build["uses"], "./.github/workflows/cmux-tui-build-package.yml")
        self.assertIs(build["with"]["macos_x64_on_linux"], True)

    def test_build_package_default_keeps_the_mac(self) -> None:
        wf = load("cmux-tui-build-package.yml")
        inputs = wf[True]["workflow_call"]["inputs"]
        self.assertIs(inputs["macos_x64_on_linux"]["default"], False)

    def test_linux_leg_routes_to_linux_and_skips_zigbuild(self) -> None:
        text = (WORKFLOWS / "cmux-tui-build-package.yml").read_text()
        self.assertIn('os.environ["LINUX_RUNNER"] if os.environ.get("MACOS_X64_ON_LINUX") == "true"', text)
        steps = {s.get("name"): s for s in load("cmux-tui-build-package.yml")["jobs"]["build"]["steps"]}
        self.assertIn("matrix.darwin_on_linux != true", steps["Install cargo-zigbuild"]["if"])
        self.assertIn("matrix.darwin_on_linux != true", steps["Build cmux-tui (Linux cross)"]["if"])
        self.assertEqual(steps["Build cmux-tui (macOS on Linux)"]["if"], "matrix.darwin_on_linux == true")
        self.assertIn("macos-cross.sh toolchain", steps["Install macOS cross toolchain (darwin on Linux)"]["run"])
        for binary in ("cmux-tui --bin cmux-tui --bin cmux-tui-hook", "cmux-relay", "chatmux-relay"):
            self.assertIn(f"-p {binary}", steps["Build cmux-tui (macOS on Linux)"]["run"])
        runs_on = load("cmux-tui-build-package.yml")["jobs"]["build"]["runs-on"]
        self.assertIn("matrix.darwin_on_linux != true", runs_on)

    def test_cross_script_parses_and_has_its_stubs(self) -> None:
        script = ROOT / "scripts/ci/macos-cross.sh"
        subprocess.run(["bash", "-n", str(script)], check=True)
        self.assertIn("cargo) cmd_cargo", script.read_text())
        stubs = ROOT / "scripts/ci/macos-stubs"
        for framework in ("CoreFoundation", "Security", "SystemConfiguration", "Foundation"):
            self.assertTrue((stubs / f"{framework}.tbd").is_file(), framework)


if __name__ == "__main__":
    unittest.main()
