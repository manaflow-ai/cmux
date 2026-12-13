#!/usr/bin/env python3
"""R6 ratchet (CI v2 design, Removal rows): the five routers only shrink.

The routers pick which checks a change asks for; CI v2 step 11 (the scheduler's inputs) replaces them, and R6 deletes
them once nothing calls them. Until then none may grow and none may gain a calling workflow. Counted at cmux
feat-cmux-next, 2026-12-09: 6,000 lines, 5 files. A router that is gone leaves its row; the ratchet needs no edit
but the line below. Lower a number when a router shrinks; raising one is refused here."""
from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ROUTERS = {  # name: (max lines, workflows that may name it)
    # cmux-next-dev-landing.yml names cmux_next_route and cmux_next_base_tier only in its push paths, the copy of
    # cmux-next.yml's it was split out of (tests/test_cmux_next_dev_landing_workflow.py); its jobs call no router.
    "cmux_next_route": (1788, {"cmux-next-fast-tier-batch.yml", "cmux-next.yml", "cmux-next-dev-landing.yml",
                               "cmux-tui-artifacts.yml", "fleet-test-compile.yml", "pr-pipeline.yml"}),
    "detect_ci_change_areas": (2615, {"ci.yml"}),
    "delta_since_green": (459, {"ci-guards.yml", "ci.yml"}),
    "cmux_next_base_tier": (633, {"cmux-next-base-tier-kick.yml", "cmux-next.yml", "cmux-next-dev-landing.yml"}),
    "web_coalesce": (505, {"ci-guards.yml", "cmux-next-web.yml"}),
}


def lines(path: Path) -> int:
    return len(path.read_text(encoding="utf-8").splitlines()) if path.exists() else 0


class RouterRatchetTest(unittest.TestCase):
    def test_no_router_grows(self):
        for name, (cap, _) in ROUTERS.items():
            with self.subTest(router=name):
                self.assertLessEqual(lines(ROOT / "scripts" / "ci" / f"{name}.py"), cap,
                                     f"{name}.py grew past {cap} lines; R6 deletes the routers, it does not grow them")

    def test_no_workflow_gains_a_router(self):
        for name, (_, allowed) in ROUTERS.items():
            with self.subTest(router=name):
                found = {p.name for p in (ROOT / ".github" / "workflows").glob("*.yml")
                         if re.search(rf"\b{name}\b", p.read_text(encoding="utf-8"))}
                self.assertFalse(found - allowed, f"{sorted(found - allowed)} newly call {name}; route through the "
                                                  "scheduler's inputs (CI v2 step 11), not a router")


if __name__ == "__main__":
    unittest.main()
