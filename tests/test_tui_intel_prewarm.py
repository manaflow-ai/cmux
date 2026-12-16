#!/usr/bin/env python3
"""Unit and workflow-guard tests for async coalesced x86_64-apple-darwin companion pre-warm.

Run: python3 -m unittest tests/test_tui_intel_prewarm.py
"""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "tui_intel_prewarm.py"
PREWARM_WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-intel-prewarm.yml"
ARTIFACTS_WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-artifacts.yml"

SPEC = importlib.util.spec_from_file_location("tui_intel_prewarm", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
prewarm = importlib.util.module_from_spec(SPEC)
sys.modules["tui_intel_prewarm"] = prewarm
SPEC.loader.exec_module(prewarm)

KEY = "a" * 40
SHA = "b" * 40
DIGEST = "c" * 64


def _valid_completion(key: str = KEY) -> dict:
    return {
        "key": key,
        "binaries": {name: DIGEST for name in prewarm.ARM64_COMPLETION_REQUIRED},
    }


class TestPrewarmDecisionMatrix(unittest.TestCase):
    def test_already_warm_skips_dispatch(self) -> None:
        responses = {
            "universal.json": {"key": KEY, "commit": SHA},
            "source.json": {"key": KEY},
            "completion.json": _valid_completion(),
        }
        fetch = lambda url: next((v for k, v in responses.items() if k in url), None)
        decision = prewarm.decide_prewarm(tree_key=KEY, sha=SHA, fetch=fetch)
        self.assertEqual(decision.status, "already_warm")
        self.assertFalse(decision.dispatched)

    def test_missing_arm64_completion_defers_without_dispatch(self) -> None:
        responses = {"source.json": {"key": KEY}}
        fetch = lambda url: next((v for k, v in responses.items() if k in url), None)
        decision = prewarm.decide_prewarm(tree_key=KEY, sha=SHA, fetch=fetch)
        self.assertEqual(decision.status, "arm64_not_ready")

    def test_arm64_ready_and_missing_universal_dispatches_x86_64_only_prewarm(self) -> None:
        responses = {
            "source.json": {"key": KEY},
            "completion.json": _valid_completion(),
        }
        fetch = lambda url: next((v for k, v in responses.items() if k in url), None)
        decision = prewarm.decide_prewarm(
            tree_key=KEY,
            sha=SHA,
            fetch=fetch,
            active_dispatch_check=lambda: False,
        )
        self.assertEqual(decision.status, "dispatch")

    def test_invalid_universal_key_or_commit_is_not_treated_as_warm(self) -> None:
        responses = {
            "universal.json": {"key": "f" * 40, "commit": SHA},
            "source.json": {"key": KEY},
            "completion.json": _valid_completion(),
        }
        fetch = lambda url: next((v for k, v in responses.items() if k in url), None)
        decision = prewarm.decide_prewarm(
            tree_key=KEY,
            sha=SHA,
            fetch=fetch,
            active_dispatch_check=lambda: False,
        )
        self.assertEqual(decision.status, "dispatch")

    def test_active_dispatch_for_same_sha_avoids_duplicate_dispatch(self) -> None:
        responses = {
            "source.json": {"key": KEY},
            "completion.json": _valid_completion(),
        }
        fetch = lambda url: next((v for k, v in responses.items() if k in url), None)
        decision = prewarm.decide_prewarm(
            tree_key=KEY,
            sha=SHA,
            fetch=fetch,
            active_dispatch_check=lambda: True,
        )
        self.assertEqual(decision.status, "already_running")


class TestIntelPrewarmWorkflowGuards(unittest.TestCase):
    def test_prewarm_workflow_is_async_coalesced_and_never_triggers_on_push(self) -> None:
        doc = yaml.safe_load(PREWARM_WORKFLOW.read_text(encoding="utf-8"))
        triggers = doc.get("on", doc.get(True))
        self.assertNotIn("push", triggers)
        self.assertIn("workflow_run", triggers)
        self.assertEqual(triggers["workflow_run"]["workflows"], ["cmux-tui artifacts"])
        self.assertEqual(triggers["workflow_run"]["branches"], ["feat-cmux-next"])
        self.assertEqual(triggers["workflow_run"]["types"], ["completed"])

        conc = doc["concurrency"]
        self.assertEqual(conc["group"], "cmux-tui-intel-prewarm-feat-cmux-next")
        self.assertIs(conc["cancel-in-progress"], True)

        job = doc["jobs"]["prewarm"]
        self.assertIn("github.event.workflow_run.event == 'push'", job["if"])
        self.assertIn("vars.CMUX_TUI_INTEL_PREWARM != 'off'", job["if"])
        self.assertEqual(job["environment"], {"name": "ci-routing-agent", "deployment": False})

    def test_artifacts_workflow_owns_include_intel_key_and_coalesces_x86_64_only_builds(self) -> None:
        doc = yaml.safe_load(ARTIFACTS_WORKFLOW.read_text(encoding="utf-8"))
        inspect = next(s for s in doc["jobs"]["tree-preflight"]["steps"] if s.get("id") == "inspect")
        self.assertIn('${INCLUDE_INTEL:-}" == 1', inspect["run"])
        build_conc = doc["jobs"]["build"]["concurrency"]
        self.assertIn("intel-prewarm-feat-cmux-next", build_conc["group"])
        self.assertIn("inputs.include_intel", build_conc["cancel-in-progress"])
        self.assertIn("github.event_name == 'workflow_dispatch'", build_conc["cancel-in-progress"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
