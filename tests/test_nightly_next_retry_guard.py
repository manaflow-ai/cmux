#!/usr/bin/env python3
# guard-inputs: .github/workflows/nightly.yml
from __future__ import annotations

import datetime as dt
import importlib.util
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch


import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_ci_fork_runner_routing import parse_expression  # noqa: E402
from test_nightly_trusted_routing import evaluate  # noqa: E402


ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / "scripts/ci/nightly_next_retry_guard.py"
RETRY_DISPATCHERS = [
    ROOT / "scripts/ci/nightly-steps/retry-ask-push-group.sh",
    ROOT / "scripts/ci/nightly-steps/slot-left-retry.sh",
]
spec = importlib.util.spec_from_file_location("retry_guard", GUARD)
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)

NOW = dt.datetime(2026, 1, 1, 0, 6, tzinfo=dt.timezone.utc)
SHA = "a" * 40
PUSH = {
    "id": 91, "event": "push", "status": "in_progress",
    "head_branch": "nightly-next", "head_sha": SHA,
}


def signing_job():
    return {
        "name": "nightly-next-one",
        "status": "in_progress",
        "steps": [
            {
                "name": guard.NOTARY, "status": "completed", "conclusion": "success",
                "started_at": "2026-01-01T00:00:00Z",
            },
            {"name": "Launch smoke from a fresh home", "status": "in_progress"},
            {"name": guard.APPCAST, "status": "pending"},
        ],
    }


class NightlyNextRetryGuardTest(unittest.TestCase):
    def test_workflow_skips_recovery_when_resolver_confirms_publication(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())
        condition = parse_expression(workflow["jobs"]["retry-nightly-next"]["if"])
        published = "needs.resolve-nightly-cmux-tui-client.outputs.already_published"
        split_publish = "needs.publish-nightly.result"
        one_job = "needs.nightly-next-one.result"
        for attempt in ("1", "2"):
            context = {
                "needs.runner-preflight.result": "success",
                "github.ref": "refs/heads/nightly-next",
                "github.event_name": "workflow_dispatch",
                "inputs.nightly_next_loop_retry": attempt,
                "needs.decide.outputs.push_like": "true",
                "needs.decide.outputs.track": "nightly-next",
                "needs.decide.outputs.should_build": "true",
                "needs.decide.outputs.should_publish": "true",
                split_publish: "skipped",
                one_job: "skipped",
            }
            with self.subTest(attempt=attempt, publication="confirmed"):
                self.assertFalse(evaluate(condition, {**context, published: "true"}))
            for failed_job in (split_publish, one_job):
                with self.subTest(attempt=attempt, failed_job=failed_job):
                    self.assertTrue(evaluate(condition, {**context, failed_job: "failure"}))
                    self.assertFalse(evaluate(condition, {**context, failed_job: "failure",
                                                          "needs.decide.outputs.push_like": "false"}))
                    self.assertFalse(evaluate(condition, {**context, failed_job: "failure",
                                                          published: "true"}))

    def test_active_same_source_push_covers_retry(self):
        with patch.object(guard, "api", side_effect=[
            {"workflow_runs": [PUSH]}, {"jobs": [signing_job()]},
        ]) as api:
            self.assertEqual(guard.active_push("owner/repo", SHA, "100", NOW), 91)
            self.assertIn(f"head_sha={SHA}", api.call_args_list[0].args[0])
            self.assertIn("/91/jobs?filter=latest", api.call_args_list[1].args[0])

    def test_other_sha_own_run_dispatch_or_terminal_push_does_not_cover_retry(self):
        runs = [
            {**PUSH, "head_sha": "b" * 40},
            {**PUSH, "id": 100},
            {**PUSH, "event": "workflow_dispatch"},
            {**PUSH, "status": "completed"},
        ]
        for run in runs:
            with self.subTest(run=run), patch.object(
                guard, "api", return_value={"workflow_runs": [run]},
            ) as api:
                self.assertIsNone(guard.active_push("owner/repo", SHA, "100", NOW))
                api.assert_called_once()

    def test_failed_hung_pre_notary_or_post_feed_job_does_not_cover_retry(self):
        original = signing_job()
        self.assertFalse(guard.publishing(original, NOW + dt.timedelta(minutes=14)))
        self.assertFalse(guard.publishing({**original, "status": "completed"}, NOW))
        self.assertFalse(guard.publishing({**original, "status": "queued"}, NOW))
        for index, status, conclusion in [
            (0, "pending", None),
            (1, "completed", "failure"),
            (2, "completed", "success"),
        ]:
            with self.subTest(step=index, status=status, conclusion=conclusion):
                job = signing_job()
                job["steps"][index].update(status=status, conclusion=conclusion)
                self.assertFalse(guard.publishing(job, NOW))

    def test_notary_and_appcast_writes_are_inside_publish_phase(self):
        for index in (0, 2):
            with self.subTest(step=index):
                job = signing_job()
                job["steps"][1]["status"] = "completed"
                job["steps"][index].update(status="in_progress", conclusion=None)
                self.assertTrue(guard.publishing(job, NOW))

    def test_api_timeout_allows_retry(self):
        with patch("sys.argv", [str(GUARD), "owner/repo", SHA, "100"]), patch.object(
            guard, "api", side_effect=subprocess.TimeoutExpired("gh", 5),
        ):
            self.assertEqual(guard.main(), 1)

    def test_both_retry_dispatchers_check_before_dispatch(self):
        for script in RETRY_DISPATCHERS:
            with self.subTest(script=script.name):
                text = script.read_text()
                self.assertLess(
                    text.index("nightly_next_retry_guard.py"),
                    text.index("gh workflow run nightly.yml"),
                )


if __name__ == "__main__":
    unittest.main()
