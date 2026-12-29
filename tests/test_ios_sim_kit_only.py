#!/usr/bin/env python3
"""Pure kit-only `cmux-next-ios-sim.sh test only=...` skips the Demo app build and launch simulator.

Live runs dd6e314a1318, 4a151a6aa0e9, 1082f0150a8b, and 3f81cb556c18 ran
`test only=CmuxMobileWorkspacesTests/ClosedPageFreedTests` and each spent 163-278 s building
CmuxMobileApp.xcodeproj plus ~55 s creating/booting a separate launch simulator even though
CmuxMobileKit tests run as a standalone Swift package in dd-test on test_udid.
"""
from __future__ import annotations

import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-next-ios-sim.sh"


def script_text() -> str:
    return SCRIPT.read_text(encoding="utf-8")


def kit_only_snippet(script: str) -> str:
    start = script.index("kit_only_run=0")
    return script[start:script.index("\nroot=", start)]


class KitOnlyRunTests(unittest.TestCase):
    def eval_kit_only(self, **vars_) -> str:
        snippet = kit_only_snippet(script_text())
        env_setup = "\n".join(f"{k}={v}" for k, v in vars_.items())
        bash_src = f"""
set -euo pipefail
mode=test
kit_only=()
ui_suites=()
ui_cold=()
duress_specs=()
net_profiles=()
ui_profile=0
ui_video=0
parity_base=""
ui_products_job=""
{env_setup}
{snippet}
printf '%s' "$kit_only_run"
"""
        return subprocess.run(
            ["bash", "-c", bash_src],
            capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL,
        ).stdout

    def test_pure_kit_only_enables_fast_path(self) -> None:
        self.assertEqual(
            self.eval_kit_only(kit_only="('-only-testing:CmuxMobileWorkspacesTests/ClosedPageFreedTests')"),
            "1",
        )

    def test_bare_test_or_ui_combinations_keep_demo_build(self) -> None:
        self.assertEqual(self.eval_kit_only(), "0")
        self.assertEqual(
            self.eval_kit_only(
                kit_only="('-only-testing:CmuxMobileWorkspacesTests/ClosedPageFreedTests')",
                ui_suites="('-only-testing:CmuxMobileAppUITests/WelcomeGlideUITests')",
            ),
            "0",
        )
        self.assertEqual(
            self.eval_kit_only(
                kit_only="('-only-testing:CmuxMobileWorkspacesTests/ClosedPageFreedTests')",
                ui_video="1",
            ),
            "0",
        )
        self.assertEqual(
            self.eval_kit_only(
                kit_only="('-only-testing:CmuxMobileWorkspacesTests/ClosedPageFreedTests')",
                duress_specs="('heavy')",
            ),
            "0",
        )
        self.assertEqual(
            self.eval_kit_only(
                mode="all",
                kit_only="('-only-testing:CmuxMobileWorkspacesTests/ClosedPageFreedTests')",
            ),
            "0",
        )

    def test_script_guards_udid_demo_build_launch_and_packaging(self) -> None:
        src = script_text()
        self.assertIn('launch_sim_create_once() {\n    udid="$(sim_create "$sim_name"', src)
        self.assertIn('if [[ $kit_only_run -eq 0 ]]; then\n    if [[ -n "${CMUX_CI_SIM_CREATE:-}"', src)
        self.assertIn(
            'if [[ $kit_only_run -eq 1 ]]; then\n  note "- kit-only: skipped xcodegen, Demo app build and launch simulator (CmuxMobileKit tests only)"',
            src,
        )
        self.assertIn('[[ ${kit_only_run:-0} -eq 0 ]] || ios_sim_built', src)
        self.assertIn('else\n  # The app log goes through the pairing redactor', src)
        self.assertIn(
            'if [[ $kit_only_run -eq 0 ]]; then\n    if [[ "${app_log_captured:-0}" -eq 0 ]]; then\n      simctl spawn "$udid" log show',
            src,
        )


if __name__ == "__main__":
    unittest.main()
