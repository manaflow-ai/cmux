#!/usr/bin/env python3
"""Guards for .github/workflows/rc-dry-sim.yml.

rc-dry-sim simulates rc-intel-dry-run.yml against feat-cmux-next's workflow tree and ci-infra/stable's
scripts/ci overlay:
- .rc-dry-tree must check out the full /scripts/ directory so simulated nightly.yml and
  cmux-tui-artifacts.yml steps (e.g. scripts/select-ci-xcode.sh, scripts/upload-sentry-dsyms.sh)
  do not exit 127 on missing top-level scripts.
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
    def test_feat_cmux_next_sparse_checkout_includes_all_scripts(self) -> None:
        step = _checkout_by_path(".rc-dry-tree")
        self.assertIsNotNone(step, "expected actions/checkout step for .rc-dry-tree")
        sparse_lines = [
            line.strip()
            for line in str((step["with"] or {}).get("sparse-checkout") or "").splitlines()
            if line.strip()
        ]
        self.assertTrue(
            any(line in {"/scripts/", "scripts/", "scripts"} for line in sparse_lines),
            f".rc-dry-tree sparse-checkout must include all of /scripts/ (got {sparse_lines!r})",
        )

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
