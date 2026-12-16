#!/usr/bin/env python3
"""Node and Bun calls to api.github.com get a `gh-call` line like Python's and gh's (scripts/ci/api_call_log).

On 2026-12-12 the cmux job-token hour ran dry about 43 minutes after each reset while the logged calls of the
jobs explained under a twentieth of it: the gh shim, sitecustomize.py and the curl function name only bash, Python
and gh callers, and every `node`, `bun` or `bunx` script a step ran spent the hour with no line. env.sh now copies
fetch_hook.cjs to $RUNNER_TEMP/api-call-log/js, where each workflow's NODE_OPTIONS loader loads it into JavaScript
action steps, and leaves a bash step's NODE_OPTIONS and BUN_OPTIONS as it had them (cmux#81676). These tests stub fetch, so they make no network call.

Run: python3 tests/test_ci_api_call_log_js.py
"""

from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LOG = ROOT / "scripts" / "ci" / "api_call_log"
HOOK = LOG / "fetch_hook.cjs"

# Replaces fetch before the hook loads, the way a runtime's own fetch sits under it, and answers with the
# rate-limit headers GitHub sends.
STUB = """
globalThis.fetch = async (input, init) => new Response("{}", { status: 200, headers: {
  "x-ratelimit-resource": "core", "x-ratelimit-used": "41", "x-ratelimit-remaining": "4959",
  "x-ratelimit-reset": "1797079316" } });
"""
CALLS = """
(async () => {
  const r = await fetch("https://api.github.com/repos/o/r/pulls/123?per_page=1",
    { method: "PATCH", headers: { Authorization: "Bearer secret-value" } });
  await r.text();
  await fetch(new Request("https://api.github.com/graphql", { method: "POST", body: "{}" }));
  await fetch("https://example.com/x");
  process.stdout.write("done\\n");
})();
"""


def runtimes() -> list[list[str]]:
    out = []
    if shutil.which("node"):
        out.append(["node", "--require"])
    if shutil.which("bun"):
        out.append(["bun", "--preload"])
    return out


class FetchHookTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        (self.tmp / "stub.cjs").write_text(STUB)
        (self.tmp / "calls.js").write_text(CALLS)

    def env(self, **extra: str) -> dict[str, str]:
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("API_CALL_LOG", "NODE_OPTIONS", "BUN_OPTIONS", "GITHUB_ACTIONS"))}
        env.update(GITHUB_WORKFLOW="wf", GITHUB_JOB="jb", **extra)
        return env

    def test_each_github_call_is_one_line_with_its_hour_and_a_hash_of_the_token(self) -> None:
        if not runtimes():
            self.skipTest("no node or bun")
        for exe, flag in runtimes():
            with self.subTest(runtime=exe):
                sink = self.tmp / f"{exe}.log"
                done = subprocess.run(
                    [exe, flag, str(self.tmp / "stub.cjs"), flag, str(HOOK), str(self.tmp / "calls.js")],
                    env=self.env(API_CALL_LOG_SINK=str(sink), API_CALL_LOG_DIR=str(self.tmp)),
                    capture_output=True, text=True, timeout=60,
                )
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(done.stdout, "done\n", "the caller's own output is untouched")
                lines = [line.split("\t") for line in sink.read_text().splitlines()]
                tok = hashlib.sha256(b"secret-value").hexdigest()[:8]
                self.assertEqual(len(lines), 2, lines)
                self.assertEqual(lines[0][:3], ["gh-call", lines[0][1], "wf"])
                self.assertEqual(lines[0][3:8], ["jb", "core", "41", "4959", "1797079316"])
                self.assertEqual(lines[0][8], f"PATCH /repos/o/r/pulls/{{n}} 200 [{exe}-fetch:calls.js tok={tok}]")
                self.assertEqual(lines[1][8], f"GRAPHQL /graphql 200 [{exe}-fetch:calls.js tok=none]")
                self.assertNotIn("secret-value", sink.read_text())

    def test_no_sink_logs_nothing_and_changes_nothing(self) -> None:
        for exe, flag in runtimes():
            with self.subTest(runtime=exe):
                done = subprocess.run(
                    [exe, flag, str(self.tmp / "stub.cjs"), flag, str(HOOK), str(self.tmp / "calls.js")],
                    env=self.env(), capture_output=True, text=True, timeout=60,
                )
                self.assertEqual((done.returncode, done.stdout), (0, "done\n"), done.stderr)

    def test_a_js_action_without_env_sh_logs_to_its_own_stderr_once(self) -> None:
        """The owned runners put the hook in their own NODE_OPTIONS (cmux-ci owned-runners), so `uses:` actions'
        calls are named: no env.sh, no sink, the line goes to the step's stderr, and a second copy loads nothing."""
        for exe, flag in runtimes():
            with self.subTest(runtime=exe):
                done = subprocess.run(
                    [exe, flag, str(self.tmp / "stub.cjs"), flag, str(HOOK), flag, str(HOOK), str(self.tmp / "calls.js")],
                    env=self.env(GITHUB_ACTIONS="true"), capture_output=True, text=True, timeout=60,
                )
                self.assertEqual((done.returncode, done.stdout), (0, "done\n"), done.stderr)
                lines = [line for line in done.stderr.splitlines() if line.startswith("gh-call\t")]
                self.assertEqual(len(lines), 2, done.stderr)
                self.assertIn(f"[{exe}-fetch:calls.js tok=", lines[0])
                self.assertNotIn("secret-value", done.stderr)

    def test_env_sh_copies_the_hook_and_leaves_node_and_bun_options_alone(self) -> None:
        # A --require in a bash step's NODE_OPTIONS reached the campfire and omp session-start hooks, which persisted
        # it as the agent's resume environment (cmux#81676): the step's own options stay as the step had them.
        runner_temp = self.tmp / "rt"
        runner_temp.mkdir()
        step = runner_temp / "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.sh"
        step.write_text('printf "[%s][%s]\\n" "${NODE_OPTIONS-unset}" "${BUN_OPTIONS-unset}"\n')
        done = subprocess.run(
            ["bash", "-e", str(step)],
            env=self.env(RUNNER_OS="Linux", RUNNER_TEMP=str(runner_temp), BASH_ENV=str(LOG / "env.sh"),
                         NODE_OPTIONS="--experimental-websocket"),
            capture_output=True, text=True, timeout=60,
        )
        self.assertEqual((done.returncode, done.stdout), (0, "[--experimental-websocket][unset]\n"), done.stderr)
        hook = runner_temp / "api-call-log" / "js" / "fetch_hook.cjs"
        self.assertEqual(hook.read_bytes(), HOOK.read_bytes())

    def run_step(self, script: str, tag: str, **env: str) -> subprocess.CompletedProcess:
        runner_temp = self.tmp / tag
        runner_temp.mkdir()
        step = runner_temp / "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.sh"
        step.write_text(script)
        return subprocess.run(
            ["bash", "-e", str(step)],
            env=self.env(RUNNER_OS="Linux", RUNNER_TEMP=str(runner_temp), BASH_ENV=str(LOG / "env.sh"), **env),
            capture_output=True, text=True, timeout=60,
        )

    def test_loader_is_dropped_wherever_it_sits_in_node_options(self) -> None:
        loader = "--import=data:text/javascript,import{existsSync%20as%20e}from%22node:fs%22;if(e(1))import(2)"
        cases = {
            f"--foo {loader} --bar": "[--foo --bar]",
            f"{loader} --bar": "[--bar]",
            f"--foo {loader}": "[--foo]",
            loader: "[unset]",
            "--foo --bar": "[--foo --bar]",
            f'--title="a  b" {loader}': '[--title="a  b"]',
        }
        for i, (given, want) in enumerate(cases.items()):
            with self.subTest(given=given):
                done = self.run_step('printf "[%s]\\n" "${NODE_OPTIONS-unset}"\n', f"loader{i}", NODE_OPTIONS=given)
                self.assertEqual((done.returncode, done.stdout), (0, want + "\n"), done.stderr)

    def test_a_nested_bash_keeps_the_path_executables_and_sets_no_debug_trap(self) -> None:
        # The step shell wraps python3 and curl; a bash a script starts inside it must see the PATH executables and
        # carry no trap of ours (scripts/install-git-hooks.sh refuses a function named python3).
        done = self.run_step(
            'python3 -c pass\nbash -c \'printf "%s|%s|[%s]\\n" "$(command -v python3)" "$(command -v curl)" "$(trap -p DEBUG)"\'\n',
            "nested")
        self.assertEqual(done.returncode, 0, done.stderr)
        py, curl, trap = done.stdout.strip().split("|")
        self.assertTrue(py.startswith("/") and curl.startswith("/"), done.stdout)
        self.assertEqual(trap, "[]", done.stdout)

    def test_the_loader_strip_is_not_traced_by_bash_x(self) -> None:
        loader = "--import=data:text/javascript,import{existsSync%20as%20e}from%22node:fs%22;if(e(1))import(2)"
        runner_temp = self.tmp / "xtrace"
        runner_temp.mkdir()
        step = runner_temp / "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.sh"
        step.write_text("true\n")
        done = subprocess.run(
            ["bash", "-x", str(step)],
            env=self.env(RUNNER_OS="Linux", RUNNER_TEMP=str(runner_temp), BASH_ENV=str(LOG / "env.sh"),
                         NODE_OPTIONS=loader),
            capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("import=data", done.stderr)

    def test_env_sh_without_the_hook_leaves_node_options_alone(self) -> None:
        # A job that fetched the older file list (env.sh, gh, sitecustomize.py, isolated.py) has no fetch_hook.cjs.
        src = self.tmp / "old"
        src.mkdir()
        for name in ("env.sh", "gh", "sitecustomize.py", "isolated.py"):
            shutil.copy2(LOG / name, src / name)
        runner_temp = self.tmp / "rt2"
        runner_temp.mkdir()
        step = runner_temp / "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.sh"
        step.write_text('printf "[%s][%s]\\n" "${NODE_OPTIONS-unset}" "${BUN_OPTIONS-unset}"\n')
        done = subprocess.run(
            ["bash", "-e", str(step)],
            env=self.env(RUNNER_OS="Linux", RUNNER_TEMP=str(runner_temp), BASH_ENV=str(src / "env.sh")),
            capture_output=True, text=True, timeout=60,
        )
        self.assertEqual((done.returncode, done.stdout), (0, "[unset][unset]\n"), done.stderr)


if __name__ == "__main__":
    unittest.main()
