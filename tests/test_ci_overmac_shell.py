#!/usr/bin/env python3
from __future__ import annotations

import http.client
import importlib.util
import io
import json
import os
import re
import runpy
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
own_sleep = runpy.run_path(str(Path(__file__).resolve().parent / "own_clock.py"))["own_sleep"]  # patches one module's time.sleep
SPEC = importlib.util.spec_from_file_location("overmac_shell", ROOT / "scripts/ci/overmac-shell.py")
assert SPEC and SPEC.loader
overmac_shell = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(overmac_shell)


class OvermacShell(unittest.TestCase):
    def test_lease_step_gets_runner_rust_homes(self):
        # The lease HOME is empty: without these a bare `rustup target add` finds no toolchain (run 49811824535).
        import tempfile
        with tempfile.TemporaryDirectory() as home:
            os.makedirs(os.path.join(home, ".rustup"))
            os.makedirs(os.path.join(home, ".cargo"))
            env = {"HOME": home, "PATH": "/a/bin:/usr/bin", "RUSTUP_HOME": "", "CARGO_HOME": "/job/cargo"}
            with mock.patch.dict(os.environ, env):
                argv = overmac_shell.step_argv("step.sh")
        self.assertIn(f"RUSTUP_HOME={home}/.rustup", argv)
        self.assertNotIn(f"CARGO_HOME={home}/.cargo", argv)
        self.assertEqual(argv[-2:], ["/bin/bash", "step.sh"])

    def test_without_overmac_exec_runs_the_step_directly(self):
        with mock.patch.dict(os.environ, {"CMUX_OVERMAC_EXEC": ""}), \
                mock.patch.object(overmac_shell.subprocess, "run", return_value=mock.Mock(returncode=7)) as run:
            self.assertEqual(overmac_shell.main(["step.sh"]), 7)
        run.assert_called_once_with(["/bin/bash", os.path.abspath("step.sh")], check=False)

    def test_overmac_exec_streams_output_and_releases_lease(self):
        calls = []

        def fake_call(method, path, body=None):
            calls.append((method, path, body))
            if method == "POST" and path == "/leases":
                return {"id": "om1"}
            if method == "POST" and path == "/leases/om1/exec":
                return {"id": "ex1"}
            if method == "GET":
                return {"done": True, "exit_code": 4, "offset": 3, "output": "ok\n"}
            return {}

        with mock.patch.dict(os.environ, {"CMUX_OVERMAC_EXEC": "1", "GITHUB_RUN_ID": "9", "GITHUB_JOB": "swift"}), \
                mock.patch.object(overmac_shell, "call", side_effect=fake_call), \
                mock.patch.object(overmac_shell.os, "getpid", return_value=42), \
                mock.patch.object(overmac_shell.os, "getcwd", return_value="/workspace"), \
                mock.patch("sys.stdout", new_callable=io.StringIO) as stdout:
            result = overmac_shell.main(["step.sh"])

        self.assertEqual(result, 4)
        self.assertEqual(stdout.getvalue(), "ok\n")
        self.assertEqual([method for method, _, _ in calls], ["POST", "POST", "GET", "DELETE"])
        self.assertEqual(calls[0][2]["holder_pid"], 42)
        self.assertEqual(calls[0][2]["home_quota_gb"], 0)
        self.assertEqual(calls[1][1], "/leases/om1/exec")
        self.assertEqual(calls[-1][1], "/leases/om1")

    def test_overmac_falls_back_on_missing_or_refused_socket(self):
        for exc in (FileNotFoundError("missing"), ConnectionRefusedError("refused"), PermissionError("denied")):
            with mock.patch.dict(os.environ, {"CMUX_OVERMAC_EXEC": "1", "CMUX_GUI_BACKEND": "", "CMUX_GUI_BACKEND_FALLBACK": ""}), \
                    mock.patch.object(overmac_shell, "call", side_effect=exc), \
                    mock.patch.object(overmac_shell.subprocess, "run", return_value=mock.Mock(returncode=3)) as run, \
                    mock.patch("sys.stderr", new_callable=io.StringIO):
                self.assertEqual(overmac_shell.main(["step.sh"]), 3)
            run.assert_called_once_with(["/bin/bash", os.path.abspath("step.sh")], check=False)

    def test_overmac_socket_unavailable_can_fallback_to_host_world(self):
        with mock.patch.dict(os.environ, {"CMUX_OVERMAC_EXEC": "1", "CMUX_GUI_BACKEND_FALLBACK": "host-world"}), \
                mock.patch.object(overmac_shell, "call", side_effect=ConnectionRefusedError("refused")), \
                mock.patch.object(overmac_shell, "host_world", return_value=5) as hw, \
                mock.patch("sys.stderr", new_callable=io.StringIO):
            self.assertEqual(overmac_shell.main(["step.sh"]), 5)
        hw.assert_called_once_with(os.path.abspath("step.sh"))

    def test_host_world_cancellation_reaps_child_and_removes_world(self):
        import signal
        import subprocess
        import sys
        import tempfile
        import time

        for sig in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signal=sig.name), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                receipt = root / "receipt"
                ready = root / "ready"
                script = root / "step.sh"
                script.write_text(
                    'trap "" TERM INT\n'
                    'printf "%s\\n%s\\n" "$' '$" "$CMUX_GUI_WORLD_DIR" > "$WORLD_RECEIPT"\n'
                    ': > "$WORLD_READY"\n'
                    'exec /bin/sleep 60\n'
                )
                proc = subprocess.Popen(
                    [sys.executable, str(ROOT / "scripts/ci/overmac-shell.py"),
                     "--backend", "host-world", str(script)],
                    env={**os.environ, "TMPDIR": str(root),
                         "WORLD_RECEIPT": str(receipt), "WORLD_READY": str(ready)},
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                child_pid = None
                world = None
                try:
                    deadline = time.monotonic() + 10
                    while not ready.exists():
                        self.assertIsNone(proc.poll(), "launcher exited before readiness")
                        self.assertLess(time.monotonic(), deadline, "child failed to start")
                        time.sleep(0.01)
                    child, world = receipt.read_text().splitlines()
                    child_pid = int(child)
                    proc.send_signal(sig)
                    self.assertEqual(proc.wait(timeout=10), 128 + sig)
                    self.assertFalse(Path(world).exists(), "world survived cancellation")
                    with self.assertRaises(ProcessLookupError):
                        os.kill(child_pid, 0)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait(timeout=5)
                    # A regression must not strand our fixture's own process.
                    if child_pid is None and ready.exists():
                        child, world = receipt.read_text().splitlines()
                        child_pid = int(child)
                    if child_pid is not None and world is not None and Path(world).exists():
                        try:
                            os.killpg(child_pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass

    def test_explicit_fallback_policy_never_silently_runs_direct(self):
        cases = ((None, 3, 1, 0), ("", 3, 1, 0), ("  ", 3, 1, 0),
                 ("direct", 3, 1, 0), (" HOST-WORLD ", 5, 0, 1),
                 ("fail", 1, 0, 0), ("host_world", 2, 0, 0), ("auto", 2, 0, 0))
        for raw, status, direct_calls, host_calls in cases:
            with self.subTest(fallback=raw), mock.patch.dict(os.environ, {
                "CMUX_GUI_BACKEND": "overmac",
                "CMUX_OVERMAC_EXEC": "1",
            }, clear=True):
                if raw is not None:
                    os.environ["CMUX_GUI_BACKEND_FALLBACK"] = raw
                with mock.patch.object(overmac_shell, "call", side_effect=FileNotFoundError("missing")), \
                        mock.patch.object(overmac_shell, "direct", return_value=3) as direct, \
                        mock.patch.object(overmac_shell, "host_world", return_value=5) as host, \
                        mock.patch("sys.stderr", new_callable=io.StringIO) as stderr:
                    self.assertEqual(overmac_shell.main(["step.sh"]), status)
                    self.assertEqual(direct.call_count, direct_calls)
                    self.assertEqual(host.call_count, host_calls)
                    if status == 2:
                        self.assertIn("unsupported CMUX_GUI_BACKEND_FALLBACK", stderr.getvalue())
                    elif status == 1:
                        self.assertIn("fallback disabled", stderr.getvalue())

    def test_host_world_backend_isolates_home_and_cleans_up(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "env.txt"
            script = Path(tmp) / "step.sh"
            script.write_text(f'printf "%s\\n%s\\n%s\\n" "$HOME" "$TMPDIR" "$CMUX_GUI_WORLD_DIR" > "{out_file}"\n')
            rc = overmac_shell.main(["--backend", "host-world", str(script)])
            self.assertEqual(rc, 0)
            home, tmpdir, world = out_file.read_text().splitlines()
            self.assertNotEqual(home, os.environ.get("HOME"))
            self.assertTrue(home.startswith(world + os.sep))
            self.assertTrue(tmpdir.startswith(home + os.sep))
            self.assertFalse(Path(world).exists(), "host-world dir must be removed after step exits")

    def test_host_world_overrides_inherited_writable_xdg_dirs(self):
        import tempfile
        keys = ("XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME",
                "XDG_STATE_HOME", "XDG_RUNTIME_DIR")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            inherited = {key: str(root / "parent" / key) for key in keys}
            for path in inherited.values():
                Path(path).mkdir(parents=True)
            output = root / "xdg.txt"
            script = root / "step.sh"
            script.write_text(
                'for key in ' + ' '.join(keys) + '; do\n'
                '  dir="${!key}"\n'
                '  test -d "$dir" || exit 11\n'
                '  printf "%s\\n" "$dir"\n'
                '  printf probe > "$dir/probe" || exit 12\n'
                'done > "$HOST_WORLD_TEST_OUTPUT"\n'
                'printf "%s\\n" "$CMUX_GUI_WORLD_DIR" >> "$HOST_WORLD_TEST_OUTPUT"\n'
            )
            with mock.patch.dict(os.environ, {**inherited, "HOST_WORLD_TEST_OUTPUT": str(output)}):
                self.assertEqual(overmac_shell.main(["--backend", "host-world", str(script)]), 0)
            *dirs, world = output.read_text().splitlines()
            self.assertEqual(len(dirs), len(keys))
            self.assertEqual(len(set(dirs)), len(keys))
            for key, path in zip(keys, dirs):
                self.assertNotEqual(path, inherited[key])
                self.assertTrue(Path(world) in Path(path).parents, f"{key}: {path}")
                self.assertEqual(list(Path(inherited[key]).iterdir()), [], key)
            self.assertFalse(Path(world).exists())

    def test_exec_reapplies_job_path_that_daemon_drops(self):
        calls = []

        def fake_call(method, path, body=None):
            calls.append((method, path, body))
            if method == "POST" and path == "/leases":
                return {"id": "om1"}
            if method == "POST":
                return {"id": "ex1"}
            return {"done": True, "exit_code": 0, "offset": 0, "output": ""}

        # An empty HOME: a runner whose own HOME holds .rustup would add RUSTUP_HOME (test_lease_step_gets_runner_rust_homes).
        import tempfile
        with tempfile.TemporaryDirectory() as home, \
                mock.patch.dict(os.environ, {"CMUX_OVERMAC_EXEC": "1", "PATH": "/home/x/.cargo/bin:/usr/bin", "HOME": home}), \
                mock.patch.object(overmac_shell, "call", side_effect=fake_call):
            overmac_shell.main(["step.sh"])
        argv = calls[1][2]["argv"]
        self.assertEqual(argv[:2], ["/usr/bin/env", "PATH=/home/x/.cargo/bin:/usr/bin"])
        self.assertEqual(argv[2], "/bin/bash")

    def run_step(self, answers):
        """main() against overmacd answering each request with the next of `answers` (an exception is raised; one that
        is a TimeoutError first spends the request's whole timeout), on a clock only sleeps and timeouts move."""
        clock, asked = [0.0], []

        class Overmacd:
            def __init__(self, _path, timeout=30):
                self.timeout = timeout

            def request(self, method, path, _body, _headers):
                asked.append((method, path))

            def getresponse(self):
                answer = answers.pop(0) if len(answers) > 1 else answers[0]
                if isinstance(answer, Exception):
                    if isinstance(answer, TimeoutError):
                        clock[0] += self.timeout
                    raise answer
                status, body = answer
                return mock.Mock(status=status, read=lambda: json.dumps(body).encode())

            def close(self):
                pass

        def sleep(seconds):
            clock[0] += seconds

        with tempfile.TemporaryDirectory() as tmp:
            env = Path(tmp) / "env"
            env.touch()
            with mock.patch.dict(os.environ, {"CMUX_OVERMAC_EXEC": "1", "GITHUB_ENV": str(env)}), \
                    mock.patch.object(overmac_shell, "SOCKET", tmp), \
                    mock.patch.object(overmac_shell, "UnixHTTP", Overmacd), \
                    mock.patch.object(overmac_shell.time, "monotonic", lambda: clock[0]), \
                    own_sleep(overmac_shell, sleep), \
                    mock.patch("sys.stdout", new_callable=io.StringIO) as stdout, \
                    mock.patch("sys.stderr", new_callable=io.StringIO) as stderr:
                code = overmac_shell.main(["step.sh"])
            return mock.Mock(code=code, asked=asked, seconds=clock[0], out=stdout.getvalue(), err=stderr.getvalue(),
                             env=env.read_text())

    SLOW = (504, {"error": "console check timed out after 5s: this Mac is too slow to say who is logged in"})
    NOBODY = (503, {"error": "no console user is logged in: instances run in the console's GUI session"})
    DONE = (200, {"done": True, "exit_code": 0, "offset": 3, "output": "ok\n"})

    def test_a_slow_console_check_is_asked_again(self):
        step = self.run_step([self.SLOW, self.SLOW, (200, {"id": "om1"}), (200, {"id": "ex1"}), self.DONE, (200, {})])
        self.assertEqual((step.code, step.out, step.env), (0, "ok\n", ""))
        self.assertEqual(step.asked.count(("POST", "/leases")), 3)

    def test_one_dropped_reply_does_not_lose_the_step(self):
        dropped = http.client.RemoteDisconnected("Remote end closed connection without response")
        step = self.run_step([(200, {"id": "om1"}), (200, {"id": "ex1"}), dropped, self.DONE, (200, {})])
        self.assertEqual((step.code, step.out, step.env), (0, "ok\n", ""))
        self.assertEqual(step.asked.count(("POST", "/leases/om1/exec")), 1)

    def test_a_mac_that_stays_slow_ends_the_step_as_stalled(self):
        for answer in (self.SLOW, TimeoutError("timed out")):
            with self.subTest(answer=answer):
                step = self.run_step([answer])
                self.assertEqual((step.code, step.env), (overmac_shell.STALLED_EXIT, "CMUX_MACHINE_STALLED=1\n"))
                self.assertRegex(step.err, "(?m)^overmac-shell: machine stalled: no answer in ")
                self.assertGreater(step.seconds, 100)
                self.assertLessEqual(step.seconds, overmac_shell.STALL_LIMIT_SECONDS)

    def test_nobody_logged_in_is_not_a_stall(self):
        step = self.run_step([self.NOBODY])
        self.assertEqual((step.code, step.env, step.seconds), (1, "", 0))
        self.assertEqual(step.asked, [("POST", "/leases")])
        self.assertNotIn("machine stalled", step.err)

    def test_a_command_whose_answer_was_lost_is_never_started_twice(self):
        step = self.run_step([(200, {"id": "om1"}), ConnectionResetError("reset"), (200, {})])
        self.assertEqual(step.code, overmac_shell.STALLED_EXIT)
        self.assertEqual(step.asked, [("POST", "/leases"), ("POST", "/leases/om1/exec"), ("DELETE", "/leases/om1")])

    def test_workflow_routes_each_gui_job_before_side_fallback(self):
        workflow = (ROOT / ".github/workflows/cmux-next.yml").read_text()
        for job in ("swift-test", "daemon-test", "generated-files"):
            start = workflow.index(f"  {job}:\n")
            after_header = start + len(f"  {job}:\n")
            next_match = re.search(r"\n  [A-Za-z0-9][A-Za-z0-9_-]*:\n", workflow[after_header:])
            next_job = after_header + next_match.start() if next_match else len(workflow)
            block = workflow[start:next_job]
            runs_on = next(line for line in block.splitlines() if "runs-on:" in line)
            self.assertIn("contains(needs.macos-placement.outputs.overmac_jobs", runs_on)
            self.assertLess(
                runs_on.index("overmac_jobs"),
                runs_on.index("vars.CI_SIDE_LANE_RUNNER || fromJSON(vars.RUNNER_POOLS).macos_26"),
            )
            self.assertIn('shell: python3 "${{ github.workspace }}/scripts/ci/overmac-shell.py" {0}', block)
            self.assertIn(f"contains(needs.macos-placement.outputs.overmac_jobs, ' {job} ')", block)

    def test_default_shell_scripts_are_anchored_when_steps_change_directory(self):
        # A relative script in a job default shell resolves against each step's
        # working-directory, so a step under Packages/... cannot find it.
        offenders = []
        loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            raw = path.read_text(encoding="utf-8")
            if "\\" not in raw and "shell" not in raw:
                continue
            doc = yaml.load(raw, Loader=loader) or {}
            for name, job in (doc.get("jobs") or {}).items():
                run_defaults = ((job or {}).get("defaults") or {}).get("run") or {}
                shell = str(run_defaults.get("shell") or "")
                # An expression such as ${{ github.workspace }} anchors what follows it.
                anchored = gh_expressions.EXPRESSION.sub("/", shell)
                relative = [
                    token for token in anchored.split()
                    if re.search(r"\.(py|sh|rb|js)$", token)
                    and not token.startswith(("/", "$", "~", "%"))
                ]
                if not relative:
                    continue
                moved = run_defaults.get("working-directory") or any(
                    step.get("working-directory") and not step.get("shell")
                    for step in job.get("steps") or []
                )
                if moved:
                    offenders.append(f"{path.name}:{name}: {shell}")
        self.assertEqual(offenders, [], "anchor the script, e.g. ${{ github.workspace }}/scripts/...")


if __name__ == "__main__":
    unittest.main()
