"""Tests for the fast workflow graph gate."""
from __future__ import annotations

import pathlib
import sys
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import workflow_gate  # noqa: E402


def _wf(jobs, events=None):
    return {"on": events or {"pull_request": {}}, "jobs": jobs}


def _job(*steps, **extra):
    return {"runs-on": "ubuntu-latest", "steps": list(steps), **extra}


class WorkflowGateTests(unittest.TestCase):
    def test_routes_include_yaml_on_boolean_key(self):
        self.assertEqual(
            workflow_gate.workflow_events({True: {"push": {}, "pull_request": {}}}),
            ["push", "pull_request"],
        )


    def test_unreachable_event_route_is_reported(self):
        findings = workflow_gate.route_findings(_wf({"never": _job({"run": "echo no"}, **{"if": "false"})}))
        self.assertEqual({f["rule"] for f in findings}, {"event-route-missing"})


    def test_needs_outputs_and_scripts_use_existing_lint(self):
        wf = _wf({
            "a": _job({"run": "echo ok"}),
            "b": _job({"run": "python3 scripts/does-not-exist.py"}, needs="a"),
        })
        findings = workflow_gate.lint.lint(wf, ROOT, None)
        self.assertTrue(any(f["rule"] == "script-missing" for f in findings))


    def test_shared_literal_lock_between_parallel_jobs_is_reported(self):
        wf = _wf({
            "a": _job({"run": "flock build.lock echo a"}),
            "b": _job({"run": "flock build.lock echo b"}),
        })
        findings = workflow_gate.shared_resource_findings(wf)
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0]["rule"], "shared-lock-or-dir")


    def test_shared_resource_is_allowed_when_ordered_or_run_scoped(self):
        ordered = _wf({
            "a": _job({"run": "flock build.lock echo a"}),
            "b": _job({"run": "flock build.lock echo b"}, needs="a"),
        })
        self.assertFalse(workflow_gate.shared_resource_findings(ordered))
        scoped = _wf({
            "a": _job({"run": "mkdir -p /tmp/build"}, concurrency={"group": "build-${{ github.run_id }}"}),
            "b": _job({"run": "mkdir -p /tmp/build"}, concurrency={"group": "build-${{ github.run_id }}"}),
        })
        self.assertFalse(workflow_gate.shared_resource_findings(scoped))


    def test_changed_workflows_selects_only_named_workflows(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            class Result:
                stdout = ".github/workflows/ci.yml\n.github/workflows/unrelated.yml\n"

            with mock.patch.object(workflow_gate.subprocess, "run", return_value=Result()):
                self.assertEqual(
                    workflow_gate.changed_workflows(root, "HEAD^1", (".github/workflows/ci.yml",)),
                    [".github/workflows/ci.yml"],
                )


if __name__ == "__main__":
    unittest.main()
