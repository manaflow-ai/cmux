#!/usr/bin/env python3
"""scripts/ci/merge_gating_checks.json matches the router, the merge tiers and the workflow names it describes.

The file is the one machine-readable answer to "which checks hold a merge into feat-cmux-next". It goes stale in
three ways, each caught here:
  - pr-router.yml gains, loses or renames a job, or a callee moves into a merge tier: router_jobs differs from
    what merge_gating_checks.expected_router_jobs recomputes;
  - a workflow is named "... (advisory)" and the pattern does not match it;
  - a merge-tier name matches no workflow, so the not-waited set excuses nothing real.
"""

from __future__ import annotations

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_SPEC = importlib.util.spec_from_file_location("merge_gating_checks", ROOT / "scripts" / "ci" / "merge_gating_checks.py")
mgc = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(mgc)


def workflow_names() -> dict[str, str]:
    out = {}
    for path in sorted(mgc.WORKFLOWS.glob("*.y*ml")):
        out[path.name] = mgc.workflow_name(path.name)
    return out


class MergeGatingChecksTest(unittest.TestCase):
    def setUp(self) -> None:
        self.spec = mgc.load()

    def test_router_jobs_match_the_router(self) -> None:
        self.assertEqual(mgc.drift(self.spec), [], "run python3 scripts/ci/merge_gating_checks.py check")

    def test_every_router_callee_of_pr_router_json_is_a_listed_job(self) -> None:
        callees = set(json.loads((ROOT / "scripts" / "ci" / "pr_router.json").read_text())["callees"])
        listed = {mgc.workflow_name(c) for c in callees}
        have = {job["workflow"] for job in self.spec["router_jobs"].values() if job["workflow"]}
        self.assertEqual(sorted(listed - have), [])

    def test_router_statuses_are_posted_by_the_router(self) -> None:
        text = mgc.ROUTER_WORKFLOW.read_text()
        for context in self.spec["router_statuses"]:
            self.assertIn(context, text)
            self.assertTrue(mgc.gates_status(context, self.spec), context)

    def test_advisory_named_workflows_gate_nothing(self) -> None:
        pattern = mgc.advisory_pattern(self.spec)
        for file_name, name in workflow_names().items():
            if name.lower().endswith("advisory)"):
                self.assertTrue(pattern.search(name), f"{file_name}: {name!r}")

    def test_not_waited_names_are_real_workflows(self) -> None:
        names = set(workflow_names().values())
        self.assertEqual(sorted(mgc.not_waited(self.spec) - names), [])

    def test_predicates(self) -> None:
        waived = frozenset({"rust workspaces"})
        self.assertTrue(mgc.gates_check_run("pr router", "pr pipeline / linux", self.spec, waived))
        self.assertFalse(mgc.gates_check_run("pr router", "fleet / test-compile (advisory)", self.spec, waived))
        self.assertFalse(mgc.gates_check_run("chat-size ladder", "chat-size ladder (base vs head, advisory)",
                                             self.spec, waived))
        self.assertFalse(mgc.gates_check_run("risk tier", "risk evidence", self.spec, waived))
        self.assertFalse(mgc.gates_check_run("rust workspaces", "test", self.spec, waived))
        self.assertTrue(mgc.gates_check_run(None, "Socket Security: Pull Request Alerts", self.spec, waived))
        self.assertTrue(mgc.gates_status("land gates (routed step-table checks)", self.spec))
        self.assertFalse(mgc.gates_status("next-autoland / queue", self.spec))

    def test_post_merge_tier_follows_its_switch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "tiers.json"
            tier = {"merge_tier": {"switch": "off",
                                   "post_merge": {"a.yml": {"workflow": "slow suite"}},
                                   "housekeeping": {"b.yml": {"workflow": "cleanup"}}}}
            path.write_text(json.dumps(tier))
            self.assertEqual(mgc.not_waited(self.spec, path), frozenset({"cleanup"}))
            tier["merge_tier"]["switch"] = "on"
            path.write_text(json.dumps(tier))
            self.assertEqual(mgc.not_waited(self.spec, path), frozenset({"cleanup", "slow suite"}))


if __name__ == "__main__":
    unittest.main()
