#!/usr/bin/env python3
from __future__ import annotations

import datetime as dt
import importlib.util
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch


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

    def test_push_progressing_after_signer_admission_covers_retry(self):
        job = signing_job()
        job["steps"] = [
            {
                "name": f"Point the signing steps at the build products for {SHA}",
                "status": "completed", "conclusion": "success",
                "started_at": "2026-01-01T00:00:00Z",
            },
            {"name": "Build nightly app (Release)", "status": "in_progress"},
            {"name": guard.NOTARY, "status": "queued"},
            {"name": guard.APPCAST, "status": "queued"},
        ]
        def covers_retry(now=NOW):
            with patch.object(guard, "api", side_effect=[
                {"workflow_runs": [PUSH]}, {"jobs": [job]},
            ]):
                return guard.active_push("owner/repo", SHA, "100", now) == 91

        self.assertTrue(covers_retry())
        self.assertFalse(covers_retry(NOW + dt.timedelta(minutes=14)))

        wrong_source = "b" * 40
        admitted_name = job["steps"][0]["name"]
        job["steps"][0]["name"] = f"Point the signing steps at the build products for {wrong_source}"
        self.assertFalse(covers_retry())
        job["steps"][0]["name"] = admitted_name

        job["steps"][1].update(status="completed", conclusion="failure")
        self.assertFalse(covers_retry())
        job["steps"][1].update(status="in_progress", conclusion=None)
        job["steps"][0].update(status="completed", conclusion="skipped")
        self.assertFalse(covers_retry())

    def test_failed_hung_unadmitted_or_post_feed_job_does_not_cover_retry(self):
        original = signing_job()
        self.assertFalse(guard.publishing(original, NOW + dt.timedelta(minutes=14), SHA))
        self.assertFalse(guard.publishing({**original, "status": "completed"}, NOW, SHA))
        self.assertFalse(guard.publishing({**original, "status": "queued"}, NOW, SHA))
        for index, status, conclusion in [
            (0, "pending", None),
            (1, "completed", "failure"),
            (2, "completed", "success"),
        ]:
            with self.subTest(step=index, status=status, conclusion=conclusion):
                job = signing_job()
                job["steps"][index].update(status=status, conclusion=conclusion)
                self.assertFalse(guard.publishing(job, NOW, SHA))

    def test_notary_and_appcast_writes_are_inside_publish_phase(self):
        for index in (0, 2):
            with self.subTest(step=index):
                job = signing_job()
                job["steps"][1]["status"] = "completed"
                job["steps"][index].update(status="in_progress", conclusion=None)
                self.assertTrue(guard.publishing(job, NOW, SHA))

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
