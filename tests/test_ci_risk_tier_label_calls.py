#!/usr/bin/env python3
"""risk-tier.yml's "Set the risk label" step spends GITHUB_TOKEN calls only on what it changes.

Its writes go on the repository's GITHUB_TOKEN hour, the pool that ran dry 32 min into 2026-12-11's 11:00Z hour and
answered 403 to every job after it. In the 12:00Z hour risk tier made 52 of 83 attributed calls on that pool, 16 of
them `gh label create`: when the pool refused the add-label, the step created all four labels (each refused too) and
added again. It now creates labels only when GitHub says the label is missing, and reads the labels the event
carries instead of asking for them when the PR already has a risk label.

Run: python3 tests/test_ci_risk_tier_label_calls.py
"""

from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "risk-tier.yml"
STEP = "Set the risk label"

# Logs every call; GH_ADD_FAIL makes `pr edit --add-label` fail with that message once.
FAKE_GH = """#!/bin/bash
echo "$*" >> "$GH_LOG"
if [ "$1 $2" = "pr view" ]; then printf '%s\\n' "${GH_VIEW_LABELS:-}"; exit 0; fi
if [ "$1 $2" = "pr edit" ] && [[ " $* " == *" --add-label "* ]] && [ -n "${GH_ADD_FAIL:-}" ] && [ ! -e "$GH_LOG.failed" ]; then
  touch "$GH_LOG.failed"; echo "$GH_ADD_FAIL" >&2; exit 1
fi
exit 0
"""


def step_script() -> str:
    data = yaml.safe_load(WORKFLOW.read_text())
    for job in data["jobs"].values():
        for step in job.get("steps", []):
            if step.get("name") == STEP:
                return step["run"]
    raise AssertionError(f"no step named {STEP!r}")


class RiskLabelCalls(unittest.TestCase):
    def run_step(self, label: str, event_labels: str, add_fail: str = "") -> tuple[int, list[str]]:
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            gh = bin_dir / "gh"
            gh.write_text(FAKE_GH)
            gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
            log = Path(tmp) / "gh.log"
            env = {
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "GH_LOG": str(log),
                "GH_ADD_FAIL": add_fail,
                "REPO": "o/r",
                "NUMBER": "7",
                "LABEL": label,
                "EVENT_LABELS": event_labels,
                "READ_TOKEN": "read-token",
            }
            done = subprocess.run(["bash", "-c", step_script()], env=env, capture_output=True, text=True, check=False)
            calls = log.read_text().splitlines() if log.exists() else []
            return done.returncode, calls

    def test_a_refused_add_creates_no_labels(self) -> None:
        code, calls = self.run_step("risk:low", "risk:normal", add_fail="HTTP 403: API rate limit exceeded")
        self.assertNotEqual(code, 0)
        self.assertFalse([c for c in calls if c.startswith("label create")], calls)
        self.assertEqual(len([c for c in calls if "--add-label" in c]), 1, calls)

    def test_a_missing_label_is_created_then_added(self) -> None:
        code, calls = self.run_step("risk:low", "risk:normal",
                                    add_fail="failed to update https://github.com/o/r/pull/7: 'risk:low' not found")
        self.assertEqual(code, 0, calls)
        self.assertTrue([c for c in calls if c.startswith("label create")], calls)
        self.assertEqual(len([c for c in calls if "--add-label" in c]), 2, calls)

    def test_the_event_labels_spare_the_label_read(self) -> None:
        code, calls = self.run_step("risk:low", "lane risk:normal")
        self.assertEqual(code, 0, calls)
        self.assertFalse([c for c in calls if c.startswith("pr view")], calls)
        self.assertIn("pr edit 7 --repo o/r --remove-label risk:normal", calls)

    def test_an_unchanged_label_makes_no_call(self) -> None:
        code, calls = self.run_step("risk:low", "risk:low")
        self.assertEqual(code, 0, calls)
        self.assertEqual(calls, [])

    def test_no_risk_label_in_the_event_still_reads_the_labels(self) -> None:
        code, calls = self.run_step("risk:low", "")
        self.assertEqual(code, 0, calls)
        self.assertTrue([c for c in calls if c.startswith("pr view")], calls)


if __name__ == "__main__":
    unittest.main()
