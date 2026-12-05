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
        "inputs": {},
    }


def _job_if(workflow_name: str, job_id: str) -> str:
    doc = yaml.load((WORKFLOWS / workflow_name).read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
    return str(doc["jobs"][job_id]["if"])


class ControllerWebhookGatesTest(unittest.TestCase):
    def test_superseded_cancel_defaults_to_actions_and_skips_when_controller_active(self) -> None:
        cond = _job_if("ci-pr-superseded-cancel.yml", "cancel")
        self.assertTrue(bool(expr.eval_expr(cond, _pr_context())))
        self.assertFalse(bool(expr.eval_expr(cond, _pr_context(vars_map={"CI_CONTROLLER_SUPERSEDED_CANCEL": "1"}))))
        # closed still skips regardless of variable.
        self.assertFalse(bool(expr.eval_expr(cond, _pr_context(action="closed"))))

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

    def test_ci_changes_and_cmux_next_path_route_skip_cheap_tier_when_controller_active(self) -> None:
        for wf, job_id in (
            ("ci.yml", "changes"),
            ("cmux-next.yml", "pure-checks-coalesce"),
            ("cmux-next.yml", "path_route"),
        ):
            cond = _job_if(wf, job_id)
            with self.subTest(workflow=wf, job=job_id):
                # Default (unset): Actions fallback runs cheap-tier PR pushes.
                self.assertTrue(bool(expr.eval_expr(cond, _pr_context())))
                # Controller active: cheap-tier same-repo feat-cmux-next push skips.
                self.assertFalse(bool(expr.eval_expr(cond, _pr_context(vars_map={"CI_CONTROLLER_PR_GATES": "1"}))))
                # Still runs for ready-to-land, full-ci, dev-build, forks, non-next bases, and when land tier is off.
                self.assertTrue(bool(expr.eval_expr(cond, _pr_context(labels=["ready-to-land"], vars_map={"CI_CONTROLLER_PR_GATES": "1"}))))
                self.assertTrue(bool(expr.eval_expr(cond, _pr_context(action="labeled", label="full-ci", labels=["full-ci"], vars_map={"CI_CONTROLLER_PR_GATES": "1"}))))
                self.assertTrue(bool(expr.eval_expr(cond, _pr_context(head_repo="fork/cmux", vars_map={"CI_CONTROLLER_PR_GATES": "1"}))))
                self.assertTrue(bool(expr.eval_expr(cond, _pr_context(base="main", vars_map={"CI_CONTROLLER_PR_GATES": "1"}))))
                self.assertTrue(bool(expr.eval_expr(cond, _pr_context(vars_map={"CI_CONTROLLER_PR_GATES": "1", "CI_LAND_TIER": "0"}))))

    def test_ci_ghosttykit_only_dispatch_runs_only_release_check(self) -> None:
        doc = yaml.load((WORKFLOWS / "ci.yml").read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
        inputs = doc["on"]["workflow_dispatch"]["inputs"]
        self.assertIn("ghosttykit_only", inputs)
        ctx = {
            "github": {
                "repository": "manaflow-ai/cmux",
                "repository_owner": "manaflow-ai",
                "event_name": "workflow_dispatch",
                "run_id": "999",
                "event": {},
            },
            "vars": {},
            "inputs": {"ghosttykit_only": True},
            "needs": {"changes": {"result": "skipped", "outputs": {}}},
        }
        self.assertFalse(bool(expr.eval_expr(str(doc["jobs"]["changes"]["if"]), ctx)))
        self.assertFalse(bool(expr.eval_expr(str(doc["jobs"]["fast-guards"]["if"]), ctx)))
        self.assertFalse(bool(expr.eval_expr(str(doc["jobs"]["static-preflight"]["if"]), ctx)))
        self.assertFalse(bool(expr.eval_expr(str(doc["jobs"]["ci-status"]["if"]), ctx)))
        self.assertTrue(bool(expr.eval_expr(str(doc["jobs"]["ghosttykit-release-check"]["if"]), ctx)))


if __name__ == "__main__":
    unittest.main()
