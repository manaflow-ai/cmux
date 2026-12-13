#!/usr/bin/env python3
"""Every workflow that routes a bot re-run elsewhere counts every actor the rescue re-runs as.

scripts/ci/owned_pool_rescue.py re-runs with the cmux-bot App (RESCUE_ACTORS), but ci-macos.yml and ten other
workflows sent attempt 3 to the retry runner only when github.triggering_actor was github-actions[bot]. On cmux#81676
(2026-12-13) cmux-bot re-ran ci.yml run 49083784617 again and again, and each attempt queued CLI regressions on
glaeda-root-light-xcode-27.2 again, a label with 0 of 11 runners online, so ci-status never posted.

Leo, 2026-12-04: "fix every single class of problem"

Run: python3 tests/test_ci_rerun_bot_actors.py
"""

from __future__ import annotations

import importlib.util
import json
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
sys.path.insert(0, str(ROOT / "scripts/ci"))
_spec = importlib.util.spec_from_file_location("owned_pool_rescue", ROOT / "scripts/ci/owned_pool_rescue.py")
rescue = importlib.util.module_from_spec(_spec)
sys.modules["owned_pool_rescue"] = rescue
assert _spec.loader is not None
_spec.loader.exec_module(rescue)

# One bot actor compared alone: `github.triggering_actor == 'x[bot]'` or `!=`, either order.
SINGLE = re.compile(
    r"github\.triggering_actor\s*[!=]=\s*'([^']+\[bot\])'|'([^']+\[bot\])'\s*[!=]=\s*github\.triggering_actor"
)
LIST = re.compile(r"contains\(fromJSON\('(\[[^']*\])'\),\s*github\.triggering_actor\)")


def _line(text: str, at: int) -> int:
    return text.count("\n", 0, at) + 1


def single_bot_checks(text: str) -> list[str]:
    """Each bot actor compared alone (it misses the rescue's other actors), as "line N: actor"."""
    return [f"line {_line(text, m.start())}: {m.group(1) or m.group(2)}" for m in SINGLE.finditer(text)]


def short_lists(text: str, actors: frozenset[str]) -> list[str]:
    """Each actor list that names some rescue actors but not all of them."""
    out = []
    for m in LIST.finditer(text):
        named = set(json.loads(m.group(1)))
        if named & actors and not actors <= named:
            out.append(f"line {_line(text, m.start())}: {sorted(named)} misses {sorted(actors - named)}")
    return out


class RerunBotActors(unittest.TestCase):
    def test_no_workflow_counts_only_one_bot_as_the_rescue(self) -> None:
        found = {}
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            text = path.read_text()
            problems = single_bot_checks(text) + short_lists(text, rescue.RESCUE_ACTORS)
            if problems:
                found[path.name] = problems
        self.assertEqual(found, {})

    def test_the_detectors_catch_a_single_bot_and_a_short_list(self) -> None:
        self.assertEqual(single_bot_checks("x: ${{ github.triggering_actor == 'github-actions[bot]' }}"),
                         ["line 1: github-actions[bot]"])
        self.assertEqual(len(single_bot_checks("\n'github-actions[bot]' != github.triggering_actor")), 1)
        self.assertEqual(single_bot_checks("github.triggering_actor == 'teamleaderleo'"), [])
        ok = "contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor)"
        self.assertEqual(short_lists(ok, rescue.RESCUE_ACTORS), [])
        short = "contains(fromJSON('[\"github-actions[bot]\"]'), github.triggering_actor)"
        self.assertEqual(len(short_lists(short, rescue.RESCUE_ACTORS)), 1)


if __name__ == "__main__":
    unittest.main()
