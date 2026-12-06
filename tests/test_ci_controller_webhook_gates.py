#!/usr/bin/env python3
"""Verify controller webhook gate switches (RFD 0265 step 1) keep Actions as the default fallback
and allocate zero runners for skip-all pull_request events when each repository variable is '1'."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
sys.path.insert(0, str(ROOT / "tests"))
import test_ci_pr_runs_cancel_superseded as expr  # noqa: E402
import test_ci_docs_only_prs as docs_test  # noqa: E402


def _pr_context(
    *,
    action: str = "synchronize",
    base: str = "feat-cmux-next",
    head_repo: str = "manaflow-ai/cmux",
    labels: list[str] | None = None,
    label: str = "",
    changed_files: int = 5,
    vars_map: dict[str, str] | None = None,
) -> dict:
    return {
        "github": {
            "repository": "manaflow-ai/cmux",
            "repository_owner": "manaflow-ai",
            "event_name": "pull_request",
            "run_id": "999",
            "event": {
                "action": action,
                "label": {"name": label} if label else {},
                "pull_request": {
                    "number": 70001,
                    "changed_files": changed_files,
                    "base": {"ref": base},
                    "head": {"repo": {"full_name": head_repo}, "ref": "lane/small-fix", "sha": "a" * 40},
                    "labels": [{"name": n} for n in (labels or [])],
                },
            },
        },
        "vars": dict(vars_map or {}),
        "inputs": {"same_tree_sha": ""},
    }


def _job_if(workflow_name: str, job_id: str) -> str:
    doc = yaml.load((WORKFLOWS / workflow_name).read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
    return str(doc["jobs"][job_id]["if"])


class ControllerWebhookGatesTest(unittest.TestCase):
    def test_superseded_cancel_defaults_to_actions_and_skips_when_controller_active(self) -> None:
        cond = _job_if("ci-pr-superseded-cancel.yml", "cancel")
        self.assertTrue(expr.condition(cond, _pr_context()))
        self.assertFalse(expr.condition(cond, _pr_context(vars_map={"CI_CONTROLLER_SUPERSEDED_CANCEL": "1"})))
        # closed still skips regardless of variable.
        self.assertFalse(expr.condition(cond, _pr_context(action="closed")))

    def test_docs_only_fallback_defaults_to_actions_and_keeps_over_300_and_labels(self) -> None:
        small = docs_test.pull_request_event("synchronize", changed=5)
        large = docs_test.pull_request_event("synchronize", changed=301)
        labeled = docs_test.pull_request_event("labeled", label="full-ci", changed=5)
        # Default fallback: runs for all three.
        self.assertTrue(docs_test.gate_runs(small, ""))
        self.assertTrue(docs_test.gate_runs(large, ""))
        self.assertTrue(docs_test.gate_runs(labeled, ""))
        # Controller active: skips <=300 push, keeps >300 and full-ci/dev-build labels in pull_request context.
        self.assertFalse(docs_test.gate_runs(small, "1"))
        self.assertTrue(docs_test.gate_runs(large, "1"))
        self.assertTrue(docs_test.gate_runs(labeled, "1"))


if __name__ == "__main__":
    unittest.main()
