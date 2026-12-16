#!/usr/bin/env python3
"""A bash step drops each workflow's NODE_OPTIONS loader and leaves its NODE_OPTIONS and BUN_OPTIONS as it had them.

Each workflow's NODE_OPTIONS carries a loader that loads $RUNNER_TEMP/api-call-log/js/fetch_hook.cjs into
JavaScript action steps, which BASH_ENV never reaches (cmux#81676; Leo, 2026-12-12: "maybe you guys can just
tag/know about these token uses at the start/as they're paired up"). That file must exist: env.sh copies it there
in the job's first bash step. In a bash step env.sh drops the loader wherever it sits in NODE_OPTIONS (alone,
followed by another option, or after an option a step added) and adds nothing of its own: every process the step
starts inherits those variables, and cmux's agent hooks persist NODE_OPTIONS for resume, so a --require of the CI
hook was recorded as the agent's own (tests/test_campfire_extension_install.py, test_omp_extension_install.py).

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

    def step(self, node_options: str, bun_options: str | None = None, var: str = "NODE_OPTIONS") -> str:
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("API_CALL_LOG", "GITHUB_", "PYTHON", "NODE_OPTIONS", "BUN_OPTIONS"))}
        # env.sh switches on only on a runner it knows (RUNNER_OS Linux or macOS), as in a job.
        env.update(RUNNER_TEMP=str(self.temp), BASH_ENV=str(LOG / "env.sh"), NODE_OPTIONS=node_options,
                   RUNNER_OS="macOS" if sys.platform == "darwin" else "Linux", GITHUB_WORKFLOW="wf", GITHUB_JOB="job")
        if bun_options is not None:
            env["BUN_OPTIONS"] = bun_options
        # What a child of the step inherits (a cmux agent hook persists NODE_OPTIONS for resume).
        done = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c",
                               f'env | grep "^{var}=" | cut -d= -f2- || printf "<unset>"'],
                              cwd=self.root, env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.rstrip("\n")

    def test_the_hook_the_loader_names_is_in_the_tree(self) -> None:
        self.assertIn("/api-call-log/js/fetch_hook.cjs", self.loader)
        self.assertTrue((LOG / "fetch_hook.cjs").is_file())

    def test_loader_dropped_wherever_it_sits_and_the_hook_copied(self) -> None:
        hook = self.temp / "api-call-log" / "js" / "fetch_hook.cjs"
        for given, kept in [
            (self.loader, "<unset>"),
            (f"{self.loader} --max-old-space-size=4096", "--max-old-space-size=4096"),
            (f"--max-old-space-size=4096 {self.loader}", "--max-old-space-size=4096"),
            (f"--enable-source-maps {self.loader} --no-warnings", "--enable-source-maps --no-warnings"),
        ]:
            with self.subTest(given=given.replace(self.loader, "<loader>")):
                got = self.step(given)
                self.assertNotIn("--import=data:", got)
                self.assertEqual(got, kept)
                # The loader of the job's JavaScript action steps finds its copy.
                self.assertEqual(hook.read_bytes(), (LOG / "fetch_hook.cjs").read_bytes())

    def test_bootstrap_download_list_carries_the_hook(self) -> None:
        # A job whose checkout lacks env.sh (a workflow's BASH_ENV fetches the files at GITHUB_SHA) must fetch the
        # hook too, or its JavaScript action steps find no file where the loader looks (cmux#81676 review F2).
        bad = []
        for wf in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
            text = wf.read_text()
            if "api_call_log/$x" in text and "fetch_hook.cjs" not in text.split("api_call_log/$x")[0].rsplit("for x in", 1)[-1]:
                bad.append(wf.name)
        self.assertEqual(bad, [], "BASH_ENV download list lacks fetch_hook.cjs")

    def test_step_children_inherit_no_ci_hook(self) -> None:
        # cmux#81676: a --require of the CI hook in a bash step's NODE_OPTIONS reached the campfire and omp
        # session-start hooks, which persisted it as the agent's resume environment.
        self.assertEqual(self.step("--no-warnings"), "--no-warnings")
        self.assertEqual(self.step("", bun_options="--smol", var="BUN_OPTIONS"), "--smol")
        self.assertEqual(self.step("", var="BUN_OPTIONS"), "<unset>")


if __name__ == "__main__":
    unittest.main()
