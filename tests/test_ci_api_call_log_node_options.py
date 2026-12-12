#!/usr/bin/env python3
"""A bash step drops each workflow's NODE_OPTIONS loader and hooks its own node runs with fetch_hook.cjs.

Each workflow's NODE_OPTIONS carries a loader that loads $RUNNER_TEMP/api-call-log/js/fetch_hook.cjs into
JavaScript action steps, which BASH_ENV never reaches (cmux#81676; Leo, 2026-12-12: "maybe you guys can just
tag/know about these token uses at the start/as they're paired up"). That file must exist: env.sh copies it there
in the job's first bash step. In a bash step env.sh drops the loader wherever it sits in NODE_OPTIONS (alone,
followed by another option, or after an option a step added) and puts --require of that copy first.

Run: python3 tests/test_ci_api_call_log_node_options.py
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
LOG = ROOT / "scripts" / "ci" / "api_call_log"


def workflow_loader() -> str:
    doc = yaml.safe_load((ROOT / ".github" / "workflows" / "ci.yml").read_text())
    return str(doc["env"]["NODE_OPTIONS"])


class NodeOptions(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="api-call-log-node-"))
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.temp = self.root / "runner-temp"
        self.temp.mkdir()
        self.loader = workflow_loader()

    def step(self, node_options: str) -> str:
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("API_CALL_LOG", "GITHUB_", "PYTHON", "NODE_OPTIONS", "BUN_OPTIONS"))}
        # env.sh switches on only on a runner it knows (RUNNER_OS Linux or macOS), as in a job.
        env.update(RUNNER_TEMP=str(self.temp), BASH_ENV=str(LOG / "env.sh"), NODE_OPTIONS=node_options,
                   RUNNER_OS="macOS" if sys.platform == "darwin" else "Linux", GITHUB_WORKFLOW="wf", GITHUB_JOB="job")
        done = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c",
                               'printf "%s" "${NODE_OPTIONS-<unset>}"'],
                              cwd=self.root, env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout

    def test_the_hook_the_loader_names_is_in_the_tree(self) -> None:
        self.assertIn("/api-call-log/js/fetch_hook.cjs", self.loader)
        self.assertTrue((LOG / "fetch_hook.cjs").is_file())

    def test_loader_dropped_wherever_it_sits_and_the_copy_required(self) -> None:
        hook = self.temp / "api-call-log" / "js" / "fetch_hook.cjs"
        require = f"--require={hook}"
        for given, kept in [
            (self.loader, ""),
            (f"{self.loader} --max-old-space-size=4096", "--max-old-space-size=4096"),
            (f"--max-old-space-size=4096 {self.loader}", "--max-old-space-size=4096"),
            (f"--enable-source-maps {self.loader} --no-warnings", "--enable-source-maps --no-warnings"),
        ]:
            with self.subTest(given=given.replace(self.loader, "<loader>")):
                got = self.step(given)
                self.assertNotIn("--import=data:", got)
                self.assertEqual(got, f"{require} {kept}".strip())
                self.assertEqual(hook.read_bytes(), (LOG / "fetch_hook.cjs").read_bytes())

    def test_other_options_untouched(self) -> None:
        hook = self.temp / "api-call-log" / "js" / "fetch_hook.cjs"
        self.assertEqual(self.step("--no-warnings"), f"--require={hook} --no-warnings")


if __name__ == "__main__":
    unittest.main()
