#!/usr/bin/env python3
"""scripts/ci/tui_tree_compiler_runner.py: the nightly tree's compiler legs leave the 64-vCPU class
only when the census shows it has no idle runner and the 24G owned build slots have one."""

from __future__ import annotations

import base64
import datetime as dt
import gzip
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import tui_tree_compiler_runner as picker  # noqa: E402

NOW = dt.datetime(2026, 12, 4, 15, 56, tzinfo=dt.timezone.utc)
BIG, FALLBACK = picker.BIG_LABEL, picker.FALLBACK_LABEL
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-artifacts.yml"


def runner(label: str, busy: bool, status: str = "online") -> dict:
    return {"id": 1, "name": "r", "os": "Linux", "status": status, "busy": busy,
            "labels": [{"name": "self-hosted"}, {"name": label}]}


def encode(doc: dict) -> str:
    return base64.b64encode(gzip.compress(json.dumps(doc).encode())).decode()


def document(runners: list[dict], *, age_s: int = 60, tallies: dict | None = None) -> dict:
    return {"schema": picker.SCHEMA, "repository": picker.REPOSITORY, "complete": True,
            "generated_at": (NOW - dt.timedelta(seconds=age_s)).isoformat().replace("+00:00", "Z"),
            "repository_runners": [], "runner_groups": {"Default": runners},
            "runner_group_tallies": tallies or {}}


class PickTest(unittest.TestCase):
    def test_big_with_an_idle_runner(self):
        label, _ = picker.pick([runner(BIG, True), runner(BIG, False), runner(FALLBACK, False)])
        self.assertEqual(label, BIG)

    def test_fallback_when_big_is_all_busy(self):
        # 2026-12-04 15:55Z: 8 online, 0 idle; 49 of 89 idle on the 24G slots.
        label, reason = picker.pick([runner(BIG, True)] * 8 + [runner(FALLBACK, False)] * 2)
        self.assertEqual(label, FALLBACK)
        self.assertIn("no idle runner", reason)

    def test_fallback_when_big_has_no_runner(self):
        label, _ = picker.pick([runner(BIG, False, "offline"), runner(FALLBACK, False)])
        self.assertEqual(label, FALLBACK)

    def test_big_when_neither_has_an_idle_runner(self):
        self.assertEqual(picker.pick([runner(BIG, True), runner(FALLBACK, True)])[0], BIG)

    def test_big_without_a_census(self):
        self.assertEqual(picker.pick(None)[0], BIG)


class CensusTest(unittest.TestCase):
    def test_reads_rows_and_tallies(self):
        tallies = {"elastic": [{"labels": ["self-hosted", BIG], "os": "Linux", "idle": 0, "busy": 3, "offline": 1}]}
        doc = document([runner(FALLBACK, False)], tallies=tallies)
        doc["runner_groups"]["elastic"] = []
        rows = picker.census(encode(doc), picker.REPOSITORY, now=NOW)
        self.assertEqual(picker._counts(rows, BIG), (3, 0))
        self.assertEqual(picker.pick(rows)[0], FALLBACK)

    def test_stale_census_is_none(self):
        raw = encode(document([runner(FALLBACK, False)], age_s=picker.CENSUS_MAX_AGE_SECONDS + 1))
        self.assertIsNone(picker.census(raw, picker.REPOSITORY, now=NOW))

    def test_wrong_repo_or_garbage_is_none(self):
        raw = encode(document([runner(FALLBACK, False)]))
        self.assertIsNone(picker.census(raw, "someone/else", now=NOW))
        self.assertIsNone(picker.census("not base64!", picker.REPOSITORY, now=NOW))
        self.assertIsNone(picker.census("", picker.REPOSITORY, now=NOW))

    def test_incomplete_census_is_none(self):
        doc = document([runner(FALLBACK, False)])
        doc["complete"] = False
        self.assertIsNone(picker.census(encode(doc), picker.REPOSITORY, now=NOW))


class WorkflowTest(unittest.TestCase):
    def test_tree_preflight_reads_the_pick(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("steps.compiler-runner.outputs.runner || 'cmux-owned-build-x64-64vcpu'", text)
        self.assertIn("run: python3 -I scripts/ci/tui_tree_compiler_runner.py", text)
        self.assertIn("CI_RUNNER_STATE: ${{ vars.CI_RUNNER_STATE }}", text)
        # Every sparse list of tree-preflight carries the script.
        self.assertEqual(text.count("            scripts/ci/tui_tree_compiler_runner.py\n"), 3)


if __name__ == "__main__":
    unittest.main()
