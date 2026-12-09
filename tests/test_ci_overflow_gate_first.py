#!/usr/bin/env python3
"""A small-class overflow read asks the gate label (Namespace) before the Blacksmith 2vcpu pool label.

On 2026-12-09 a burst on blacksmith-2vcpu-ubuntu-2404 held a gate job 27 min (created 15:51:15Z, started 16:18:29Z; the
label alone ran p50 826s, p90 1569s from 15:15Z to 16:15Z) because every overflow_linux_s read went straight to that one
label. Each such read now ends vars.CI_OVERFLOW_LINUX && (vars.CI_GATE_LINUX || ...overflow_linux_s), so the
CI_GATE_LINUX switch (Namespace first) moves all of them at once.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

WORKFLOWS = Path(__file__).resolve().parents[1] / ".github" / "workflows"
BARE = re.compile(r"vars\.CI_OVERFLOW_LINUX\s*&&\s*fromJSON\(vars\.RUNNER_POOLS\)\.overflow_linux_s\b")
GATED = re.compile(r"vars\.CI_OVERFLOW_LINUX\s*&&\s*\(\s*vars\.CI_GATE_LINUX\s*\|\|\s*fromJSON\(vars\.RUNNER_POOLS\)\.overflow_linux_s\s*\)")


class OverflowSmallGateFirst(unittest.TestCase):
    def test_every_small_pool_read_asks_the_gate_label_first(self) -> None:
        bare, gated = [], 0
        for f in sorted(WORKFLOWS.glob("*.yml")):
            for n, line in enumerate(f.read_text(encoding="utf-8").splitlines(), 1):
                if "overflow_linux_s" not in line:
                    continue
                gated += bool(GATED.search(line))
                if BARE.search(line):
                    bare.append(f"{f.name}:{n}")
        self.assertEqual(bare, [], "reads the Blacksmith 2vcpu pool without vars.CI_GATE_LINUX first")
        self.assertGreater(gated, 0)

    def test_gate_label_is_never_read_when_the_switch_is_off(self) -> None:
        for f in sorted(WORKFLOWS.glob("*.yml")):
            for line in f.read_text(encoding="utf-8").splitlines():
                if "CI_GATE_LINUX" in line and "overflow_linux_s" in line:
                    self.assertRegex(line, GATED.pattern, f.name)


if __name__ == "__main__":
    unittest.main()
