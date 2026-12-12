#!/usr/bin/env python3
"""Keep Mac session spill jobs off persistent Glaeda runners.

The placement job may still report a session spill for observability, but the workflow's
fallback must resolve through the disposable macOS pool.  This catches a regression where
the selector silently reintroduced ``glaeda-session-*`` and its persistent ``_work`` tree.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next.yml"
POOL_TABLE = ROOT / ".github" / "runners.json"


class DisposableMacFallback(unittest.TestCase):
    def test_session_spill_never_selects_a_persistent_runner(self) -> None:
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertNotIn(
            "needs.macos-placement.outputs.session_spill_runner",
            workflow,
            "session spill must resolve through the disposable pool, not a persistent glaeda label",
        )
        self.assertGreaterEqual(
            workflow.count("fromJSON(vars.RUNNER_POOLS).macos_26"),
            4,
            "daemon-test and generated-files must both use the disposable macos_26 pool",
        )

    def test_disposable_pool_is_declared_ephemeral(self) -> None:
        pools = POOL_TABLE.read_text(encoding="utf-8")
        match = re.search(r'"macos_26"\s*:\s*\{(?P<body>.*?)\n\s*\}', pools, re.S)
        self.assertIsNotNone(match, "macos_26 pool is missing from the runner table")
        self.assertIn('"ephemeral_only": true', match.group("body"))


if __name__ == "__main__":
    unittest.main()
