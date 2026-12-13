#!/usr/bin/env python3
"""Every workflow that routes a bot re-run elsewhere counts every actor the rescue re-runs as.

scripts/ci/owned_pool_rescue.py re-runs with the cmux-bot App (RESCUE_ACTORS), but ci-macos.yml and ten other
workflows sent attempt 3 to the retry runner only when github.triggering_actor was github-actions[bot]. On cmux#81676
(2026-12-13) cmux-bot re-ran ci.yml run 49083784617 again and again, and each attempt queued CLI regressions on
glaeda-root-light-xcode-27.2 again, a label with 0 of 11 runners online, so ci-status never posted.

The scripts that place and watch those runs count the same actors: pr_runner_pool.RESCUE_ACTOR,
owned_pool_rescue.CI_RESCUE_ACTOR, queue_janitor.py and simple_pool_picker.py each named github-actions[bot] alone,
so a cmux-bot attempt 3 that the workflows send to the retry runner was still placed and watched as a person's.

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
SCRIPTS = ROOT / "scripts" / "ci"
# In a script: a bot actor compared alone on a line about an actor, or one constant naming one bot as "the" actor.
SCRIPT_SINGLE = re.compile(r'[!=]=\s*"([\w-]+\[bot\])"|"([\w-]+\[bot\])"\s*[!=]=')
SCRIPT_CONST = re.compile(r'^\s*(\w*ACTOR)\s*=\s*"([^"]+\[bot\])"', re.M)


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


def script_single_bot_checks(text: str) -> list[str]:
    """Each place a script counts one bot as the rescue's actor, as "line N: ..."."""
    out = [f"line {_line(text, m.start())}: {m.group(1)} = {m.group(2)}" for m in SCRIPT_CONST.finditer(text)]
    for number, line in enumerate(text.splitlines(), 1):
        if "actor" not in line.lower():
            continue
        for m in SCRIPT_SINGLE.finditer(line):
            out.append(f"line {number}: compares with {m.group(1) or m.group(2)} alone")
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

    def test_no_ci_script_counts_only_one_bot_as_the_rescue(self) -> None:
        found = {}
        for path in sorted(SCRIPTS.glob("*.py")):
            problems = script_single_bot_checks(path.read_text())
            if problems:
                found[path.name] = problems
        self.assertEqual(found, {})

    def test_the_placement_counts_the_rescue_s_actors(self) -> None:
        import pr_runner_pool
        self.assertEqual(pr_runner_pool.RESCUE_ACTORS, rescue.RESCUE_ACTORS)
        for actor in rescue.RESCUE_ACTORS:
            self.assertTrue(pr_runner_pool.host_fault_retry(3, actor), actor)
            self.assertFalse(pr_runner_pool.host_fault_retry(2, actor), actor)
        self.assertFalse(pr_runner_pool.host_fault_retry(3, "teamleaderleo"))
        import simple_pool_picker
        self.assertEqual(simple_pool_picker.RESCUE_ACTORS, rescue.RESCUE_ACTORS)

    def test_the_script_detector_catches_one_bot_alone(self) -> None:
        self.assertEqual(len(script_single_bot_checks('RESCUE_ACTOR = "github-actions[bot]"\n')), 1)
        self.assertEqual(len(script_single_bot_checks('ok = actor != "github-actions[bot]"\n')), 1)
        self.assertEqual(len(script_single_bot_checks('if "cmux-bot[bot]" == triggering_actor:\n')), 1)
        self.assertEqual(script_single_bot_checks('ok = actor not in RESCUE_ACTORS\n'), [])
        self.assertEqual(script_single_bot_checks('mine = login == "github-actions[bot]"\n'), [])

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
