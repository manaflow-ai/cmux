#!/usr/bin/env python3
"""scripts/ci/cmux_tui_linux_retry_plan.py and its wiring in cmux-tui-artifacts.yml: a Linux leg that lost its
runner or failed before its compile is built again in the same run, and publish takes that result."""
from __future__ import annotations

import http.server
import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_ci_tui_routes_avoid_nightly_label import route  # noqa: E402
from workflow_jobs import jobs as workflow_jobs  # noqa: E402
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux_tui_linux_retry_plan.py"
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
PACKAGE = ROOT / ".github/workflows/cmux-tui-build-package.yml"

spec = importlib.util.spec_from_file_location("cmux_tui_linux_retry_plan", SCRIPT)
plan_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(plan_module)

COLD_X64 = "Hand a cold owned Linux x86_64 leg to the warm route"
X86 = "build-linux / build x86_64-unknown-linux-musl"
ARM = "build-linux / build aarch64-unknown-linux-musl"


def leg(name: str, conclusion: str, *failed: str, runner: str = "pool-9") -> dict:
    steps = [{"name": "Set up job", "conclusion": "success"}]
    steps += [{"name": step, "conclusion": "failure"} for step in failed]
    return {"name": name, "conclusion": conclusion, "runner_name": runner, "steps": steps}


class Plan(unittest.TestCase):
    def test_a_lost_runner_leg_is_retried_alone(self):
        # Run 46654549430: x86_64 passed, the aarch64 runner was lost (failure, no failed step).
        target_set, notes = plan_module.plan([leg(X86, "success"), leg(ARM, "failure")])
        self.assertEqual(target_set, "linux-aarch64")
        self.assertIn("lost runner", " ".join(notes))

    def test_a_setup_step_failure_is_retried(self):
        target_set, _ = plan_module.plan([leg(X86, "failure", "Restore the Linux cargo cache"), leg(ARM, "success")])
        self.assertEqual(target_set, "linux-x86_64")

    def test_the_cold_owned_x64_leg_retries_without_rebuilding_the_green_arm_leg(self):
        x64 = leg(X86, "failure", COLD_X64)
        self.assertEqual(plan_module.plan([x64, leg(ARM, "success")])[0], "linux-x86_64")
        self.assertEqual(plan_module.plan([x64, leg(ARM, "failure", BUILD)])[0], "")

    def test_both_lost_legs_are_retried_together(self):
        self.assertEqual(plan_module.plan([leg(X86, "cancelled"), leg(ARM, "failure")])[0], "linux")

    def test_a_compile_failure_retries_nothing(self):
        jobs = [leg(X86, "failure", "Build cmux-tui (Linux cross)"), leg(ARM, "failure")]
        target_set, notes = plan_module.plan(jobs)
        self.assertEqual(target_set, "")
        self.assertIn("failed in 'Build cmux-tui (Linux cross)'", " ".join(notes))

    def test_a_timeout_or_all_green_retries_nothing(self):
        self.assertEqual(plan_module.plan([leg(X86, "timed_out"), leg(ARM, "success")])[0], "")
        self.assertEqual(plan_module.plan([leg(X86, "success"), leg(ARM, "success")])[0], "")
        self.assertEqual(plan_module.plan([])[0], "")

    def test_the_command_reads_job_lines(self):
        lines = "\n".join(json.dumps(job) for job in [leg(X86, "success"), leg(ARM, "failure")])
        out = subprocess.run([sys.executable, "-I", str(SCRIPT)], input=lines, capture_output=True, text=True, check=True)
        self.assertEqual(out.stdout.splitlines()[0], "target_set=linux-aarch64")


COMPILE_LOG = """   Compiling cmux-cloud-api v0.1.0
error[E0308]: mismatched types
   --> crates/cmux-cloud-api/src/lib.rs:240:31
error: could not compile `cmux-cloud-api` (lib) due to 1 previous error
"""
KILLED_LOG = """   Compiling cmux-tui v0.1.0
error: could not compile `cmux-tui` (bin "cmux-tui")
Caused by: process didn't exit successfully: rustc (signal: 9, SIGKILL: kill)
"""
BUILD = "Build cmux-tui (Linux cross)"


class Classes(unittest.TestCase):
    """One case per class: the failed step first, then the log's text."""

    def test_lost_runner_by_steps(self):
        self.assertEqual(plan_module.classify(leg(ARM, "failure"))[0], "lost-runner")

    def test_lost_runner_by_log_text(self):
        log = "The runner has received a shutdown signal. This can happen when the runner service is stopped."
        self.assertEqual(plan_module.classify(leg(ARM, "failure", BUILD), log)[0], "lost-runner")

    def test_setup(self):
        kind, why = plan_module.classify(leg(ARM, "failure", "Install zig"))
        self.assertEqual(kind, "setup")
        self.assertIn("Install zig", why)

    def test_compile_error_names_the_rustc_error(self):
        kind, why = plan_module.classify(leg(ARM, "failure", BUILD), COMPILE_LOG)
        self.assertEqual(kind, "compile-error")
        self.assertIn("error[E0308]: mismatched types", why)

    def test_a_killed_rustc_or_an_unread_log_is_no_compile_error(self):
        self.assertEqual(plan_module.classify(leg(ARM, "failure", BUILD), KILLED_LOG)[0], "build-failed")
        self.assertEqual(plan_module.classify(leg(ARM, "failure", BUILD))[0], "build-failed")

    def test_timed_out_and_ok(self):
        self.assertEqual(plan_module.classify(leg(ARM, "timed_out"))[0], "timed-out")
        self.assertEqual(plan_module.classify(leg(ARM, "success"))[0], "ok")

    def test_only_lost_runner_and_setup_are_retried(self):
        self.assertEqual(plan_module.RETRIED, ("lost-runner", "setup"))


SHA = "f0fd1fc785cbced69ae31626d35929b232e732ba"


class WaiterReadsThePublisher(unittest.TestCase):
    """pin-cmux-tui.sh run-progress, the reading the nightly's tree wait follows: an active run whose build leg
    failed on a compile error is final at once and names the error; a lost leg or a killed rustc is not."""

    def progress(self, failed_leg: dict, log: str | None, extra: list | None = None) -> str:
        runs = {"workflow_runs": [{"id": 7, "status": "in_progress", "run_attempt": 1, "html_url": "https://example.test/runs/7"}]}
        mac = {"id": 2, "name": "build / build aarch64-apple-darwin", "status": "in_progress", "conclusion": None,
               "runner_name": "mac-1", "steps": []}
        jobs = {"jobs": [{**failed_leg, "id": 1, "status": "completed"}, mac, *(extra or [])]}

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                body = json.dumps(jobs if "/jobs" in self.path else runs).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                gh = Path(tmp) / "gh"
                (Path(tmp) / "log").write_text(log or "")
                gh.write_text(f"#!/bin/sh\n{'cat ' + str(Path(tmp) / 'log') if log is not None else 'exit 1'}\n")
                gh.chmod(gh.stat().st_mode | stat.S_IXUSR)
                env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "GITHUB_API_URL": f"http://127.0.0.1:{server.server_port}",
                       "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GH_TOKEN": "t", "TMPDIR": tmp}
                done = subprocess.run(["bash", str(ROOT / "scripts/cmux-next/pin-cmux-tui.sh"), "run-progress", SHA],
                                      capture_output=True, text=True, env=env, timeout=120)
                return done.stdout.strip()
        finally:
            server.shutdown()
            server.server_close()

    def test_a_compile_error_is_final_now_and_named(self):
        out = self.progress(leg(ARM, "failure", BUILD), COMPILE_LOG)
        self.assertTrue(out.startswith(f"failed {ARM} ("), out)
        self.assertIn("error[E0308]: mismatched types", out)
        self.assertIn("(the last attempt): https://example.test/runs/7", out)

    def test_a_killed_rustc_keeps_the_run_building(self):
        self.assertEqual(self.progress(leg(ARM, "failure", BUILD), KILLED_LOG), "building")

    def test_a_lost_leg_keeps_the_run_building_for_its_retry(self):
        self.assertEqual(self.progress(leg(ARM, "failure"), None), "building")

    def test_legs_stopped_by_the_warm_compile_check_are_final_now(self):
        stopped = {"id": 3, "name": "stop the Linux legs: the commit does not compile", "status": "completed",
                   "conclusion": "failure", "steps": []}
        out = self.progress(leg(ARM, "cancelled"), None, [stopped])
        self.assertTrue(out.startswith("failed stop the Linux legs: the commit does not compile ("), out)
        self.assertIn("(the last attempt): ", out)

    def test_an_unread_log_is_no_evidence(self):
        self.assertEqual(self.progress(leg(ARM, "failure", BUILD), None), "building")


class CompileBesideTheLegs(unittest.TestCase):
    """scripts/ci/cmux-tui-compile-beside.sh: red only on a compile error; green and no verdict cancel nothing."""

    def run_check(self, code: int, text: str = ""):
        with tempfile.TemporaryDirectory() as tmp:
            stub = Path(tmp) / "head-compile.sh"
            (Path(tmp) / "text").write_text(text)
            stub.write_text(f"#!/bin/bash\n[ \"$3\" = linux ] || exit 2\ncat {Path(tmp) / 'text'}\nexit {code}\n")
            out = Path(tmp) / "out"
            done = subprocess.run(["bash", str(ROOT / "scripts/ci/cmux-tui-compile-beside.sh"), SHA, "a" * 40], capture_output=True, text=True,
                                  env={**os.environ, "HEAD_COMPILE": str(stub), "GITHUB_OUTPUT": str(out), "RUNNER_TEMP": tmp})
            return done.returncode, out.read_text().strip(), done.stdout

    def test_green_delays_and_cancels_nothing(self):
        code, output, log = self.run_check(0)
        self.assertEqual((code, output), (0, "red=false"))
        self.assertNotIn("::error", log)

    def test_a_compile_error_is_red_and_named(self):
        code, output, log = self.run_check(1, COMPILE_LOG)
        self.assertEqual((code, output), (0, "red=true"))
        self.assertIn("::error title=cmux-tui does not compile::f0fd1fc785cb: error[E0308]: mismatched types at crates/cmux-cloud-api/src/lib.rs:240:31", log)

    def test_no_verdict_is_not_red(self):
        code, output, log = self.run_check(75, "fleet busy")
        self.assertEqual((code, output), (0, "red=false"))
        self.assertIn("no fast compile verdict", log)

    def test_the_check_starts_with_the_legs_and_gates_none(self):
        text = WORKFLOW.read_text()
        for name in ("build-linux", "build", "build-linux-retry", "publish"):
            start = text.index(f"\n  {name}:\n")
            needs = next(line for line in text[start:].splitlines() if line.startswith("    needs:"))
            self.assertNotIn("compile-check", needs, f"{name} must not wait for the compile check")
        check = text[text.index("\n  compile-check-fleet:\n"):text.index("\n  stop-linux-legs-on-compile-red:\n")]
        linux = text[text.index("\n  build-linux:\n"):text.index("\n  compile-check-fleet:\n")]
        needs = next(line for line in linux.splitlines() if line.startswith("    needs:"))
        self.assertIn(needs + "\n", check)
        self.assertIn("scripts/ci/cmux-tui-compile-beside.sh", check)
        self.assertIn("/scripts/ci/head-compile.sh", check)
        self.assertIn("fetch-depth: 2", check)

    def test_red_cancels_this_runs_linux_legs_through_their_group(self):
        text = WORKFLOW.read_text()
        stop = text[text.index("\n  stop-linux-legs-on-compile-red:\n"):text.index("\n  # LOST_LINUX_LEG_RETRIED_IN_RUN")]
        self.assertIn("needs: [tree-preflight, compile-check-fleet]", stop)
        self.assertIn("needs.compile-check-fleet.outputs.red == 'true'", stop)
        self.assertIn("cancel-in-progress: true", stop)
        # The legs' group only when red; any other outcome names a group no leg is in.
        group = ("group: ${{ needs.compile-check-fleet.outputs.red == 'true' && format('cmux-tui-build-linux-{0}-{1}', "
                 "needs.tree-preflight.outputs.key, github.run_id) || format('cmux-tui-compile-not-red-{0}', github.run_id) }}")
        self.assertIn(group, stop)
        legs = text[text.index("\n  build-linux:\n"):text.index("\n  compile-check-fleet:\n")]
        self.assertIn("format('{0}-{1}', needs.tree-preflight.outputs.key, github.run_id)", legs)


class Wiring(unittest.TestCase):
    def setUp(self):
        self.text = WORKFLOW.read_text()

    def job(self, name: str) -> str:
        start = self.text.index(f"\n  {name}:\n")
        following = re.search(r"\n  [a-z][a-z0-9-]*:\n", self.text[start + 1:])
        return self.text[start:start + 1 + following.start()] if following else self.text[start:]

    def test_only_the_primary_owned_next_build_with_a_warm_retry_route_opts_in(self):
        jobs = workflow_jobs(WORKFLOW)
        key = "cold_linux_x64_reroute"
        expression = jobs["build-linux"]["with"][key]
        context = {
            "github.repository": "manaflow-ai/cmux",
            "github.ref": "refs/heads/feat-cmux-next",
            "github.event_name": "workflow_dispatch",
            "vars.RUNNER_POOLS.linux_32": "cmux-fleet-linux-x64",
            "vars.CMUX_TUI_FAT_RUNNER": "blacksmith-32vcpu-ubuntu-2404",
        }
        self.assertEqual(route(expression, context), "True")
        self.assertEqual(route(expression, {**context, "github.event_name": "push"}), "True")
        for name, value in {
            "github.repository": "example/cmux",
            "github.ref": "refs/heads/main",
            "github.event_name": "pull_request",
            "vars.RUNNER_POOLS.linux_32": "another-runner",
            "vars.CMUX_TUI_FAT_RUNNER": "",
        }.items():
            with self.subTest(name=name):
                self.assertEqual(route(expression, {**context, name: value}), "False")
        self.assertNotIn(key, jobs["build-linux-retry"]["with"])

    def test_the_owned_x64_leg_leaves_only_after_a_confirmed_cache_miss(self):
        steps = workflow_jobs(PACKAGE)["build"]["steps"]
        names = [step.get("name") for step in steps]
        position = names.index(COLD_X64)
        self.assertLess(names.index("Restore the cargo build from R2"), position)
        self.assertLess(position, names.index(BUILD))
        expression = steps[position]["if"]
        context = {
            "inputs.cold_linux_x64_reroute": True,
            "inputs.lto": "fat",
            "github.run_attempt": 1,
            "matrix.own_vm": True,
            "matrix.cross": True,
            "matrix.target": "x86_64-unknown-linux-musl",
            "runner.os": "Linux",
            "runner.name": "owned",
            "steps.r2-cargo-target.outcome": "success",
        }
        self.assertEqual(route(expression, context), "True")
        for name, value in {
            "inputs.cold_linux_x64_reroute": False,
            "inputs.lto": "thin",
            "github.run_attempt": 2,
            "matrix.own_vm": False,
            "matrix.target": "aarch64-unknown-linux-musl",
            "runner.name": "blacksmith-32vcpu-ubuntu-2404",
            "steps.stored.outputs.hit": "true",
            "steps.r2-cargo-target.outcome": "failure",
            "steps.r2-cargo-target.outputs.cache-matched-key": "dependency-cache-key",
        }.items():
            with self.subTest(name=name):
                self.assertEqual(route(expression, {**context, name: value}), "False")

    def test_the_plan_runs_when_build_linux_failed_on_the_first_attempt(self):
        job = self.job("linux-retry-plan")
        self.assertIn("needs.build-linux.result == 'failure'", job)
        self.assertIn("github.run_attempt == 1", job)
        self.assertIn("scripts/ci/cmux_tui_linux_retry_plan.py", job)

    def test_the_retry_builds_on_the_retry_runner_now(self):
        job = self.job("build-linux-retry")
        self.assertIn("needs.linux-retry-plan.outputs.target_set != ''", job)
        self.assertIn("target_set: ${{ needs.linux-retry-plan.outputs.target_set }}", job)
        self.assertIn("linux_retry_now: true", job)
        self.assertRegex(job, r"linux_retry_runner: \$\{\{[^\n]*cmux-need-secret-nightly")
        package = PACKAGE.read_text()
        self.assertIn("linux_retry_now:", package)
        runs_on = next(line for line in package.splitlines() if line.startswith("    runs-on:") and "linux_retry_runner" in line)
        self.assertIn("(github.run_attempt > 1 || inputs.linux_retry_now) && inputs.linux_retry_runner != ''", runs_on)

    def test_publish_takes_the_retry_and_still_needs_every_linux_target(self):
        job = self.job("publish")
        condition = next(line for line in job.splitlines() if line.startswith("    if:"))
        self.assertIn("(needs.build-linux.result == 'success' || needs.build-linux-retry.result == 'success')", condition)
        needs = next(line for line in job.splitlines() if line.startswith("    needs:"))
        self.assertIn("build-linux-retry", needs)


if __name__ == "__main__":
    unittest.main()
