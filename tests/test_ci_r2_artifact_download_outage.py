#!/usr/bin/env python3
"""A fleet-store outage during a download gives up inside the step's timeout, as an infrastructure error.

cmux#46677 (run 48798336944): the store answered HTTP 502 for 192 s against a 300 s retry window and a 180 s step.
The step was killed mid-retry with only warnings logged and an empty directory, and later steps blamed the PR."""
import contextlib
import importlib.util
import io
import os
import re
import subprocess
import sys
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("r2_artifact_client", ROOT / ".github/actions/r2-artifact/artifact.py")
client = importlib.util.module_from_spec(spec)
spec.loader.exec_module(client)


class Clock:
    def __init__(self):
        self.now = 1000.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class DownloadOutageTests(unittest.TestCase):
    def run_download(self, budget: str | None):
        clock = Clock()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        out = Path(tmp.name) / "output"
        env = {"INPUT_NAME": "web-bundles", "INPUT_PATH": str(Path(tmp.name) / "dest"), "GITHUB_RUN_ID": "1",
               "GITHUB_OUTPUT": str(out), "ACTIONS_ID_TOKEN_REQUEST_URL": "https://t.invalid/x",
               "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "b"}
        if budget is not None:
            env["INPUT_MAX_WAIT_SECONDS"] = budget
        calls = []

        def urlopen(req, timeout=None):
            calls.append(clock.now)
            if "t.invalid" in req.full_url:
                raise _Ok()
            raise urllib.error.HTTPError(req.full_url, 502, "Bad Gateway", {}, io.BytesIO(b"bad gateway"))

        class _Ok(Exception):
            pass

        stdout = io.StringIO()
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(client, "STARTED", clock.now), \
                mock.patch.object(client.time, "monotonic", clock.monotonic), \
                mock.patch.object(client.time, "sleep", clock.sleep), \
                mock.patch.object(client, "oidc_token", lambda: "token"), \
                mock.patch.object(client.urllib.request, "urlopen", urlopen), \
                contextlib.redirect_stdout(stdout):
            with self.assertRaises(SystemExit) as raised:
                client.download()
        return raised.exception.code, stdout.getvalue(), out.read_text() if out.exists() else "", clock.now - 1000.0

    def test_502_for_longer_than_the_budget_fails_loudly_as_infrastructure(self):
        code, log, outputs, elapsed = self.run_download("120")
        self.assertEqual(code, 1)
        self.assertLessEqual(elapsed, 120.0)
        error = [line for line in log.splitlines() if line.startswith("::error")]
        self.assertEqual(len(error), 1, log)
        self.assertIn("HTTP 502", error[0])
        self.assertIn("fleet artifact store", error[0])
        self.assertIn("failure_kind=infrastructure", outputs)
        # The marker scripts/ci/infra_failure.py (the land judge's infra list) already reads.
        found = subprocess.run([sys.executable, "-I", str(ROOT / "scripts/ci/infra_failure.py"), "classify"],
                               input=error[0], text=True, capture_output=True)
        self.assertEqual(found.returncode, 0, found.stdout + found.stderr)

    def test_without_a_budget_the_old_window_still_applies(self):
        # Downloads are reads: with no budget they use READ_HANDOFF_WINDOW (cmux#80561), still shorter than writes.
        _, _, _, elapsed = self.run_download(None)
        self.assertGreater(elapsed, client.READ_HANDOFF_WINDOW - 30)
        self.assertLessEqual(elapsed, client.READ_HANDOFF_WINDOW)
        self.assertLess(client.READ_HANDOFF_WINDOW, client.HANDOFF_WINDOW)

    def test_every_download_step_times_out_after_the_action_budget(self):
        action = (ROOT / ".github/actions/r2-artifact/download/action.yml").read_text()
        budget = int(re.search(r'max-wait-seconds:.*?default: "(\d+)"', action, re.S).group(1))
        checked = 0
        for workflow in sorted((ROOT / ".github/workflows").glob("*.yml")):
            text = workflow.read_text()
            for step in re.split(r"\n(?=\s*- (?:name|id|uses):)", text):
                if "./.github/actions/r2-artifact/download" not in step or "max-wait-seconds" in step:
                    continue
                m = re.search(r"timeout-minutes:\s*(\d+)", step)
                if m:
                    checked += 1
                    self.assertGreater(int(m.group(1)) * 60, budget + 30,
                                       f"{workflow.name}: a download step's timeout is inside the retry budget")
        self.assertGreater(checked, 0)


if __name__ == "__main__":
    unittest.main()
