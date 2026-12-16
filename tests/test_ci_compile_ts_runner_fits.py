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
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-fast-gates.yml"
VOCAB = ROOT / ".github" / "runner-vocabulary.json"
TSGOLINT_PEAK_GIB = 7.71


class CompileTsRunnerFits(unittest.TestCase):
    def runs_on(self) -> str:
        return workflow_jobs.runs_on(workflow_jobs.jobs(WORKFLOW)["compile-ts"])

    def test_the_overflow_reads_the_m_pool_not_the_bare_variable(self) -> None:
        runs_on = self.runs_on()
        self.assertIn("vars.CI_OVERFLOW_LINUX && fromJSON(vars.RUNNER_POOLS || '{}').overflow_linux_m", runs_on)
        self.assertNotIn("|| vars.CI_OVERFLOW_LINUX ||", runs_on,
                         "the bare overflow variable can name the 4x8, where webviews' tsgolint is SIGKILLed")

    def test_the_m_class_holds_tsgolint_with_headroom(self) -> None:
        vocab = json.loads(VOCAB.read_text())
        m = next(c for c in vocab["sizes"] if c["key"] == "m")
        self.assertGreaterEqual(m["mem_gib"], TSGOLINT_PEAK_GIB * vocab["headroom"]["mem"])


if __name__ == "__main__":
    unittest.main()
