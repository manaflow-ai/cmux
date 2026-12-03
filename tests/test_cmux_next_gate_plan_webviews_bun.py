#!/usr/bin/env python3
"""gate-plan names a freestyle-run.sh whose webviews VM runs the bun webviews/package.json declares.

On 2026-12-03 the omnibar revert gate (f1e8bb3a) built its web bundles with the primary hq checkout's
freestyle-run.sh, 32,818 commits behind hq main: its webviews snapshot had bun 1.4.2 (WEBVIEWS_BUN) and it
did not install the declared bun, so build-web-bundles.sh refused ("needs bun 1.4.4 or newer") on every run.
hq main had long pinned a 1.4.4 snapshot and installs the declared bun on a --sync run. gate-plan now
prefers the installed copy of hq main and refuses, before any VM starts, a tool whose webviews snapshot
bun is older than the declared one and that cannot install it.
"""
from __future__ import annotations

import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
spec = importlib.util.spec_from_file_location("gate_plan", ROOT / "scripts" / "cmux-next" / "gate-plan.py")
gate_plan = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate_plan)

STALE_MAIN_TS = 'const WEBVIEWS_BUN = "1.4.2";\nconst SNAPSHOTS = { webviews: "sh-old" };\n'
CURRENT_MAIN_TS = ('const WEBVIEWS_BUN = "1.4.4";\nfunction declaredBun(dir: string): string { return ""; }\n'
                   'function bunStep(want: string): string { return ""; }\n')
BAKED_ONLY_MAIN_TS = 'const WEBVIEWS_BUN = "1.4.9";\n'


def tool(root: Path, main_ts: str) -> Path:
    script = root / "scripts" / "freestyle-run.sh"
    (script.parent / "freestyle-run").mkdir(parents=True)
    script.write_text("#!/bin/bash\n")
    (script.parent / "freestyle-run" / "main.ts").write_text(main_ts)
    return script


class WebviewsBun(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="gate-plan-bun-"))
        self.declared = gate_plan.declared_webviews_bun()

    def test_the_declared_bun_is_read(self):
        self.assertRegex(self.declared, r"^\d+\.\d+\.\d+$")

    def test_a_stale_tool_is_refused(self):
        stale = tool(self.tmp / "primary", STALE_MAIN_TS)
        problem = gate_plan.webviews_bun_problem(stale, "1.4.4")
        self.assertIsNotNone(problem)
        self.assertIn("1.4.2", problem)

    def test_a_tool_that_installs_the_declared_bun_passes(self):
        self.assertIsNone(gate_plan.webviews_bun_problem(tool(self.tmp / "main", CURRENT_MAIN_TS), "1.4.4"))

    def test_a_snapshot_with_a_new_enough_bun_passes(self):
        self.assertIsNone(gate_plan.webviews_bun_problem(tool(self.tmp / "baked", BAKED_ONLY_MAIN_TS), "1.4.4"))

    def test_the_installed_main_copy_wins_over_a_stale_checkout(self):
        stale = tool(self.tmp / "primary", STALE_MAIN_TS)
        installed = tool(self.tmp / "tools" / "current", CURRENT_MAIN_TS)
        os.environ["CMUX_HQ_TOOLS_HOME"] = str(self.tmp / "tools")
        try:
            self.assertEqual(gate_plan.freestyle_run_tool(self.tmp / "primary", "1.4.4"), installed)
        finally:
            del os.environ["CMUX_HQ_TOOLS_HOME"]
        self.assertTrue(stale.is_file())

    def test_no_fit_tool_stops_the_plan(self):
        tool(self.tmp / "primary", STALE_MAIN_TS)
        os.environ["CMUX_HQ_TOOLS_HOME"] = str(self.tmp / "no-tools")
        try:
            with self.assertRaises(SystemExit) as stop:
                gate_plan.freestyle_run_tool(self.tmp / "primary", "1.4.4")
        finally:
            del os.environ["CMUX_HQ_TOOLS_HOME"]
        self.assertIn("bun", str(stop.exception))


if __name__ == "__main__":
    unittest.main()
