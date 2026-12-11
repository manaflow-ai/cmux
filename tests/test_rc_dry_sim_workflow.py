#!/usr/bin/env python3
"""Guards for .github/workflows/rc-dry-sim.yml.

rc-dry-sim simulates rc-intel-dry-run.yml against feat-cmux-next's workflow tree and ci-infra/stable's
scripts/ci overlay:
- .rc-dry-tree must include scripts/upload-sentry-dsyms.sh so cmux-tui-artifacts.yml's sentry-dsyms job
  does not exit 127 during simulation.
- .rc-dry-overlay must check out ci-infra/stable's scripts/ci (or vars.CI_INFRA_PIN) and pass
  --overlay-root .rc-dry-overlay when rc_dry.py supports it, matching live nightly.yml's ci-infra overlay.
- Optional array expansions under set -euo pipefail must use bash 3.2-safe ${arr[@]+"${arr[@]}"} guards.
"""
from __future__ import annotations

from pathlib import Path
import re
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/rc-dry-sim.yml"


def _steps() -> list[dict]:
    data = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    return [step for job in data["jobs"].values() for step in job.get("steps", [])]


def _checkout_by_path(path: str) -> dict | None:
    for step in _steps():
        uses = str(step.get("uses") or "")
        with_cfg = step.get("with") or {}
        if uses.startswith("actions/checkout@") and with_cfg.get("path") == path:
            return step
    return None


def _simulate_step() -> dict:
    for step in _steps():
        if "rc_dry.py" in str(step.get("run") or ""):
            return step
    raise AssertionError("rc-dry-sim.yml has no step invoking rc_dry.py")


class RcDrySimWorkflowTest(unittest.TestCase):
    def test_feat_cmux_next_sparse_checkout_includes_sentry_dsyms_script(self) -> None:
        step = _checkout_by_path(".rc-dry-tree")
        self.assertIsNotNone(step, "expected actions/checkout step for .rc-dry-tree")
        sparse_lines = [
            line.strip()
            for line in str((step["with"] or {}).get("sparse-checkout") or "").splitlines()
            if line.strip()
        ]
        self.assertIn("scripts/upload-sentry-dsyms.sh", sparse_lines)

    def test_feat_cmux_next_sparse_checkout_includes_every_top_level_script(self) -> None:
        # Run 48780882314 (2026-12-11): nightly.yml's build-nightly-app 'Select Xcode' runs
        # ./scripts/select-ci-xcode.sh, which the list left out, so the simulator saw exit 127.
        # nightly.yml and cmux-tui-artifacts.yml start many top-level scripts/*.sh and *.py
        # (install-zig-ci.sh, sign-cmux-bundle.sh, prune_nightly_release_assets.py, ...);
        # one file per line falls behind each new one, so the list takes them all.
        step = _checkout_by_path(".rc-dry-tree")
        self.assertIsNotNone(step, "expected actions/checkout step for .rc-dry-tree")
        with_cfg = step.get("with") or {}
        self.assertEqual(str(with_cfg.get("sparse-checkout-cone-mode")).lower(), "false")
        sparse_lines = [
            line.strip()
            for line in str(with_cfg.get("sparse-checkout") or "").splitlines()
            if line.strip()
        ]
        self.assertIn("scripts/*.sh", sparse_lines)
        self.assertIn("scripts/*.py", sparse_lines)

    def test_checks_out_ci_infra_stable_overlay_and_passes_overlay_root(self) -> None:
        step = _checkout_by_path(".rc-dry-overlay")
        self.assertIsNotNone(step, "expected actions/checkout step for .rc-dry-overlay")
        with_cfg = step.get("with") or {}
        self.assertIs(with_cfg.get("persist-credentials"), False)
        self.assertIn("ci-infra/stable", str(with_cfg.get("ref") or ""))
        sparse_lines = [
            line.strip()
            for line in str(with_cfg.get("sparse-checkout") or "").splitlines()
            if line.strip()
        ]
        self.assertIn("scripts/ci", sparse_lines)

        run_script = str(_simulate_step().get("run") or "")
        self.assertIn(".rc-dry-overlay/scripts/ci/nightly-steps/decide.cjs", run_script)
        self.assertIn("--overlay-root .rc-dry-overlay", run_script)
        # Avoid pipefail + grep -q SIGPIPE hazard on python3 --help.
        self.assertNotRegex(run_script, r"rc_dry\.py\s+--help[^\n]*\|\s*grep\s+[^\n]*-q")

    def test_simulate_step_guards_empty_arrays_for_bash_32(self) -> None:
        run_script = str(_simulate_step().get("run") or "")
        self.assertIn('${base[@]+"${base[@]}"}', run_script)
        self.assertIn('${overlay[@]+"${overlay[@]}"}', run_script)
        # Ensure bare unguarded "${base[@]}" or "${overlay[@]}" does not remain outside ${arr[@]+...}.
        stripped = run_script.replace('${base[@]+"${base[@]}"}', "").replace(
            '${overlay[@]+"${overlay[@]}"}', ""
        )
        self.assertIsNone(re.search(r'"\$\{(?:base|overlay)\[@\]\}"', stripped))


if __name__ == "__main__":
    unittest.main()
