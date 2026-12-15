#!/usr/bin/env python3
"""The optional signer comparison uses the client already fetched by submission."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
ACTION = ROOT / ".github/actions/nightly-sign-shadow/action.yml"


class SignerShadowClientTest(unittest.TestCase):
    def setUp(self):
        self.steps = yaml.safe_load(ACTION.read_text())["runs"]["steps"]
        self.compare = next(s["run"] for s in self.steps if s.get("if") == "${{ inputs.mode == 'compare' }}")

    def test_only_submission_fetches_client(self):
        fetches = [s for s in self.steps if s.get("uses") == "./.github/actions/fleet-client"]
        self.assertEqual(len(fetches), 1)
        self.assertEqual(fetches[0]["if"], "${{ inputs.mode == 'sync' || inputs.mode == 'submit' || inputs.mode == 'start' }}")

    def run_comparison(self, root, **overrides):
        env = dict(os.environ, RUNNER_TEMP=str(root), RUNNER_NAME="test", LIVE_APP=str(root),
                   HOME=str(root), GITHUB_STEP_SUMMARY=str(root / "summary"), DEADLINE="5s")
        env.pop("CMUX_CI_CLIENT", None)
        env.update(overrides)
        return subprocess.run(["bash", "-eo", "pipefail", "-c", self.compare], cwd=ROOT, env=env,
                              capture_output=True, text=True, timeout=10)

    def test_missing_receipt_skips_even_without_client(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = self.run_comparison(Path(tmp))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("no submitted step", result.stdout)

    def test_missing_job_client_does_not_use_an_unselected_home_client(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "signer-shadow.json").write_text('{"id":"shadow-id"}\n')
            installed = root / ".local/bin/cmux-ci"
            installed.parent.mkdir(parents=True)
            installed.write_text("#!/bin/sh\ntouch \"$RUNNER_TEMP/invoked\"\nexit 2\n")
            installed.chmod(0o755)
            result = self.run_comparison(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("no build-fleet client", result.stdout)
            self.assertFalse((root / "invoked").exists())

    def test_selected_client_receives_the_original_bounded_wait(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "signer-shadow.json").write_text('{"id":"shadow-id"}\n')
            client = root / "client"
            client.write_text("#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$RUNNER_TEMP/args\"\nexit 2\n")
            client.chmod(0o755)
            result = self.run_comparison(root, CMUX_CI_CLIENT=str(client))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("not finished", result.stdout)
            self.assertEqual((root / "args").read_text().splitlines(),
                             ["wait", "shadow-id", "--deadline", "5s", "--full-log", str(root / "signer-shadow.log")])


if __name__ == "__main__":
    unittest.main()
