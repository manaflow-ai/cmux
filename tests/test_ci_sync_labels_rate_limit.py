#!/usr/bin/env python3
"""scripts/ci/sync_labels.py on a spent API quota: wait for a near reset, else defer with exit 0 (no network).

Detector for the class "an idempotent writer job turns main red because a shared quota was spent":
main's Labels sync / apply was red 2 h on 2026-11-29 from one `API rate limit exceeded for installation` 403.
"""

from __future__ import annotations

import importlib.util
import io
import sys
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/sync_labels.py"
WORKFLOW = ROOT / ".github/workflows/labels-sync.yml"
SPEC = importlib.util.spec_from_file_location("sync_labels", SCRIPT)
sync_labels = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
sys.modules["sync_labels"] = sync_labels
SPEC.loader.exec_module(sync_labels)

QUOTA_BODY = '{"message": "API rate limit exceeded for installation."}'


class RateLimitWait(unittest.TestCase):
    def test_spent_quota_reads_the_reset(self):
        headers = {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "1060"}
        self.assertEqual(sync_labels.rate_limit_wait(403, headers, QUOTA_BODY, now=1000), 60)

    def test_retry_after_wins(self):
        self.assertEqual(sync_labels.rate_limit_wait(429, {"retry-after": "30"}, "", now=0), 30)

    def test_message_only_is_a_rate_limit_with_unknown_wait(self):
        self.assertIsNone(sync_labels.rate_limit_wait(403, {}, QUOTA_BODY))

    def test_permission_403_is_not_a_rate_limit(self):
        headers = {"x-ratelimit-remaining": "4000"}
        self.assertIs(sync_labels.rate_limit_wait(403, headers, '{"message": "Resource not accessible"}'), False)
        self.assertIs(sync_labels.rate_limit_wait(404, {}, QUOTA_BODY), False)


class MainOnRateLimit(unittest.TestCase):
    def run_main(self, waits):
        calls = []

        def fake_fetch(repo, token):
            calls.append(repo)
            if waits:
                raise sync_labels.RateLimited("GET labels: 403 rate limit", waits.pop(0))
            return {}

        slept = []
        out = io.StringIO()
        with mock.patch.dict("os.environ", {"GH_TOKEN": "t"}), mock.patch.object(
            sync_labels, "fetch_existing", fake_fetch
        ), mock.patch.object(sync_labels, "request", lambda *a, **k: None), redirect_stdout(out):
            code = sync_labels.main(["--repo", "o/r"], sleep=slept.append)
        return code, calls, slept, out.getvalue()

    def test_near_reset_waits_then_syncs(self):
        code, calls, slept, out = self.run_main([40.0])
        self.assertEqual(code, 0)
        self.assertEqual(len(calls), 2)
        self.assertEqual(slept, [42.0])
        self.assertIn("created", out)

    def test_far_reset_defers_green_with_a_warning(self):
        code, calls, slept, out = self.run_main([3000.0])
        self.assertEqual((code, len(calls), slept), (0, 1, []))
        self.assertIn("::warning title=Labels sync deferred::", out)

    def test_second_limit_after_waiting_defers(self):
        code, calls, slept, out = self.run_main([10.0, 10.0])
        self.assertEqual((code, len(calls)), (0, 2))
        self.assertIn("deferred", out)

    def test_other_http_errors_still_fail(self):
        def boom(repo, token):
            raise SystemExit("GET labels failed: 404")

        with mock.patch.dict("os.environ", {"GH_TOKEN": "t"}), mock.patch.object(sync_labels, "fetch_existing", boom):
            with self.assertRaises(SystemExit):
                sync_labels.main(["--repo", "o/r"], sleep=lambda s: None)


class WorkflowReapplies(unittest.TestCase):
    def test_schedule_reruns_apply(self):
        workflow = yaml.safe_load(WORKFLOW.read_text())
        triggers = workflow.get("on", workflow.get(True))
        self.assertTrue(triggers.get("schedule"), "a deferred sync needs a scheduled re-run")
        self.assertNotIn("schedule", str(workflow["jobs"]["apply"].get("if", "")), "apply must run on the schedule")


if __name__ == "__main__":
    unittest.main()
