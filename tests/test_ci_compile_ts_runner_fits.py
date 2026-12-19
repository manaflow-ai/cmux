"""The routed TypeScript typecheck (cmux-next-fast-gates.yml compile-ts) never overflows onto an 8 GiB runner.

compile-ts runs the webviews typecheck, whose tsgolint (`vp check`) peaks at 7.71 GiB RSS on its own (measured on the
fleet at 81e8efd5, 2026-12-11; 6.19 GiB even with GOMEMLIMIT=5GiB). The bare `vars.CI_OVERFLOW_LINUX` has named the
Namespace 4x8 (8 GiB), where tsgolint was SIGKILLed: 3 of 3 sampled 4x8 attempts in the 24 h to 2026-12-11 05:40Z
("Linting could not start", jobs 148984495521, 148984079448, 149752774419), 0 of 22 on the 16 GiB Blacksmith 4vcpu.
So while the switch is on it reads the m class pool (RUNNER_POOLS.overflow_linux_m: 4 cores, 16 GiB, derived from
.github/runner-vocabulary.json), and the owned fallback asks the m size word.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-fast-gates.yml"
VOCAB = ROOT / ".github" / "runner-vocabulary.json"
TSGOLINT_PEAK_GIB = 7.71


class CompileTsRunnerFits(unittest.TestCase):
    def runs_on(self) -> str:
        return str(yaml.safe_load(WORKFLOW.read_text())["jobs"]["compile-ts"]["runs-on"])

    def test_the_overflow_reads_the_m_pool_not_the_bare_variable(self) -> None:
        runs_on = self.runs_on()
        self.assertIn("vars.CI_OVERFLOW_LINUX && fromJSON(vars.RUNNER_POOLS || '{}').overflow_linux_m", runs_on)
        self.assertNotIn("|| vars.CI_OVERFLOW_LINUX ||", runs_on,
                         "the bare overflow variable can name the 4x8, where webviews' tsgolint is SIGKILLed")

    def test_the_m_class_holds_tsgolint_with_headroom(self) -> None:
        vocab = json.loads(VOCAB.read_text())
        m = next(c for c in vocab["sizes"] if c["key"] == "m")
        self.assertGreaterEqual(m["mem_gib"], TSGOLINT_PEAK_GIB * vocab["headroom"]["mem"])

    def test_the_compile_preflight_web_build_reads_the_m_pool(self) -> None:
        # The same 8 GiB shape killed the preflight web bundle build (exit 137, run 48825063892 on cmux#46379, the run
        # where compile-ts lost tsgolint): measured 7.29 GiB p95 with 11 OOM kills in 135 runs.
        preflight = ROOT / ".github" / "workflows" / "cmux-next-compile-preflight.yml"
        runs_on = str(yaml.safe_load(preflight.read_text())["jobs"]["web"]["runs-on"])
        self.assertIn("vars.CI_OVERFLOW_LINUX && fromJSON(vars.RUNNER_POOLS || '{}').overflow_linux_m", runs_on)
        self.assertNotIn("|| vars.CI_OVERFLOW_LINUX ||", runs_on)


if __name__ == "__main__":
    unittest.main()
