#!/usr/bin/env python3
"""app-pointer-shadow.yml: the publisher has enough time to publish before its step timeout.

The shadow is continue-on-error and its script exits 0 on every error, but an Actions step timeout is not an error
the script sees. The merged-head run on 2026-12-10 needed just over nine minutes to scan 200 commits and emit its
row. The step runs the script under `timeout --signal=INT` with a measured ten-minute minimum budget and room below
the step's own timeout: SIGINT raises KeyboardInterrupt, which main() catches ("skipped: ..."), and a timeout's 124
exit is a warning, not a failure.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/app-pointer-shadow.yml"
SCRIPT = "scripts/ci/app_pointer_publisher.py"
MIN_PUBLISHER_BUDGET_SECONDS = 600


def publisher_step(text: str) -> str:
    steps = re.split(r"(?m)^      - ", text)
    found = [s for s in steps[1:] if SCRIPT in s]  # steps[0] is the header and the job keys
    if len(found) != 1:
        raise AssertionError(f"expected one step that runs {SCRIPT}, found {len(found)}")
    return found[0]


def budget_problems(step: str) -> list[str]:
    limit = re.search(r"(?m)^\s+timeout-minutes:\s*(\d+)\s*$", step)
    if not limit:
        return ["the publisher step has no timeout-minutes"]
    wrap = re.search(r"timeout --signal=INT --kill-after=(\d+) (\d+) python3 " + re.escape(SCRIPT), step)
    if not wrap:
        return [f"the publisher step does not run {SCRIPT} under `timeout --signal=INT --kill-after=K N`"]
    problems = []
    if int(wrap.group(2)) < MIN_PUBLISHER_BUDGET_SECONDS:
        problems.append(f"publisher budget {wrap.group(2)} s is below the measured {MIN_PUBLISHER_BUDGET_SECONDS} s minimum")
    if int(wrap.group(1)) + int(wrap.group(2)) + 15 > int(limit.group(1)) * 60:
        problems.append(f"budget {wrap.group(2)} s + kill-after {wrap.group(1)} s leaves under 15 s of the "
                        f"{limit.group(1)}-minute step")
    if not re.search(r'"\$code" -eq 124', step):
        problems.append("a timeout's 124 exit is not turned into a warning")
    return problems


class PointerShadowBudget(unittest.TestCase):
    def test_publisher_stops_inside_its_step_timeout(self):
        self.assertEqual(budget_problems(publisher_step(WORKFLOW.read_text(encoding="utf-8"))), [])

    def test_detects_the_unbounded_step(self):
        bare = "name: x\n        timeout-minutes: 5\n        run: python3 " + SCRIPT + "\n"
        self.assertTrue(budget_problems(bare))
        tight = ("name: x\n        timeout-minutes: 5\n        run: |\n          timeout --signal=INT --kill-after=20 "
                 "290 python3 " + SCRIPT + '\n          if [ "$code" -eq 124 ]; then exit 0; fi\n')
        self.assertTrue(budget_problems(tight))


if __name__ == "__main__":
    unittest.main()
