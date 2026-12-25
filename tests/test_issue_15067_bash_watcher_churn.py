#!/usr/bin/env python3
"""Measure bash watcher launches separately from the normal prompt lifecycle.

The old PR poller has no production callers after #2585. Exercise it explicitly
to reproduce its launch cost, then require retirement to leave no sleeping jobs.
The normal-lifecycle case is a separate oracle: it already passed before removal.
All shells, sockets, and logs belong to this test, not to a running cmux app.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import os
from pathlib import Path
import select
import shutil
import signal
import socket
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
INTEGRATION = ROOT / "Resources/shell-integration/cmux-bash-integration.bash"


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


def stop_shell(shell: subprocess.Popen) -> str:
    if shell.poll() is None:
        try:
            _, error = shell.communicate("stop\n", timeout=10)
        except subprocess.TimeoutExpired:
            os.killpg(shell.pid, signal.SIGKILL)
            _, error = shell.communicate(timeout=5)
        return error
    return ""


def _run_measurement(*, legacy: bool, panes: int, bindir: Path) -> dict:
    mode = "legacy" if legacy else "prompt"
    with tempfile.TemporaryDirectory(prefix="cmux15067-", dir="/tmp") as directory, ExitStack() as stack:
        root = Path(directory)
        server = stack.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM))
        server.bind(str(root / "socket"))
        shells = []
        ready_checks = []
        for pane in range(panes):
            home = root / str(pane)
            home.mkdir()
            (home / ".git").mkdir()
            (home / ".git/HEAD").write_text("ref: refs/heads/feature/old\n")
            env = {
                "PATH": f"{bindir}:/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME": str(home), "TMPDIR": str(home), "TERM": "dumb", "LC_ALL": "C",
                "CMUX_SOCKET_PATH": str(root / "socket"),
                "CMUX_TAB_ID": f"tab-15067-{os.getpid()}-{mode}",
                "CMUX_PANEL_ID": f"panel-15067-{os.getpid()}-{mode}-{pane}",
                "CMUX_TEST_INTEGRATION": str(INTEGRATION),
                "CMUX_TEST_SLEEP_LOG": str(home / "sleeps"),
                "CMUX_TEST_GH_LOG": str(home / "gh"),
                "CMUX_TEST_SEND_LOG": str(home / "send"),
            }
            script = (
                'set -m\ncd "$HOME"\nsource "$CMUX_TEST_INTEGRATION"\n'
                '_cmux_send() { printf "%s\\n" "$1" >> "$CMUX_TEST_SEND_LOG"; }\n'
                '_CMUX_TTY_NAME=test; _CMUX_TTY_REPORTED=1\n'
                'trap \'if declare -F _cmux_halt_pr_poll_loop >/dev/null; then '
                '_cmux_halt_pr_poll_loop; fi\' EXIT\n'
                '_cmux_prompt_command\n'
            )
            if legacy:
                # Isolate the timer from Darwin's identity provider and
                # GitHub. The real identity guard is covered by #10926.
                # This is an explicit legacy invocation, not a prompt path.
                script += (
                    'if declare -F _cmux_start_pr_poll_loop >/dev/null; then '
                    '_cmux_capture_shell_start_time() { _CMUX_SHELL_START_TIME=1000000000; }; '
                    '_cmux_watcher_parent_alive() { kill -0 "$1"; }; '
                    '_cmux_run_pr_probe_with_timeout() { :; }; '
                    '_cmux_start_pr_poll_loop "$PWD" 1; fi\n'
                )
            else:
                script += (
                    'printf "ref: refs/heads/feature/new\\n" > .git/HEAD\n'
                    '_cmux_prompt_command\n'
                    '_cmux_preexec_command "gh pr merge 42"\n'
                    ':; _cmux_prompt_command\n'
                )
            script += 'printf "READY\\n"\nIFS= read -r stop\n'
            shell = subprocess.Popen(
                ["/bin/bash", "--noprofile", "--norc", "-c", script], env=env,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                text=True, start_new_session=True,
            )
            stack.callback(stop_shell, shell)
            shells.append((shell, home))
            assert shell.stdout is not None
            ready = _readable([shell.stdout], 15)
            ready_checks.append((bool(ready), shell.stdout.readline() if ready else ""))

        # Observation window, not synchronization: measure recurring work
        # while Python waits, so the driver adds no shell sleep launches.
        time.sleep(2.2)  # sleep-ok: the observation window the recurring work is counted over
        shell_results = []
        for shell, _ in shells:
            error = stop_shell(shell)
            shell_results.append((shell.returncode, error))
        counts = []
        gh_exists = []
        sends = []
        for _, home in shells:
            path = home / "sleeps"
            counts.append(len(path.read_text().splitlines()) if path.exists() else 0)
            gh_exists.append((home / "gh").exists())
            sends.append((home / "send").read_text() if (home / "send").exists() else "")
        return {
            "ready_checks": ready_checks,
            "shell_results": shell_results,
            "counts": counts,
            "gh_exists": gh_exists,
            "sends": sends,
            "summary": f"{mode}: panes={panes}, sleeps={counts}",
        }


class BashWatcherChurnTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        # Pre-write static executable stubs on the main thread before ThreadPoolExecutor to avoid ETXTBSY.
        cls._shared_bin = Path(tempfile.mkdtemp(prefix="cmux15067-bin-", dir="/tmp"))
        cls.addClassCleanup(shutil.rmtree, cls._shared_bin, True)
        # Count each actual external sleep invocation; retain its real delay.
        (cls._shared_bin / "sleep").write_text(
            '#!/bin/bash\nprintf "%s\\n" "$*" >> "$CMUX_TEST_SLEEP_LOG"\nexec /bin/sleep "$@"\n'
        )
        (cls._shared_bin / "sleep").chmod(0o755)
        (cls._shared_bin / "gh").write_text(
            '#!/bin/bash\nprintf "%s\\n" "$*" >> "$CMUX_TEST_GH_LOG"\nexit 1\n'
        )
        (cls._shared_bin / "gh").chmod(0o755)
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_prompt = pool.submit(_run_measurement, legacy=False, panes=2, bindir=cls._shared_bin)
            f_legacy = pool.submit(_run_measurement, legacy=True, panes=4, bindir=cls._shared_bin)
            cls._results = {
                (False, 2): f_prompt.result(),
                (True, 4): f_legacy.result(),
            }

    def _verify_result(self, res: dict) -> tuple[list[int], list[str]]:
        for is_ready, line in res["ready_checks"]:
            self.assertTrue(is_ready, "bash did not finish the prompt lifecycle")
            # Prompt hooks may write terminal protocol escapes before READY.
            self.assertIn("READY", line)
        for rc, error in res["shell_results"]:
            self.assertEqual(rc, 0)
            self.assertNotIn("command not found", error)
        for exists in res["gh_exists"]:
            self.assertFalse(exists, "bash must leave GitHub polling to the app")
        print(res["summary"], flush=True)
        return res["counts"], res["sends"]

    def measure(self, *, legacy: bool, panes: int) -> tuple[list[int], list[str]]:
        cached = self._results.get((legacy, panes))
        if cached is not None:
            return self._verify_result(cached)
        return self._verify_result(_run_measurement(legacy=legacy, panes=panes, bindir=self._shared_bin))

    def test_retired_poller_cannot_spawn_recurring_sleeps(self) -> None:
        counts, _ = self.measure(legacy=True, panes=4)
        self.assertEqual(counts, [0] * 4, "obsolete per-pane PR pollers still launch sleep")

    def test_prompt_branch_and_pr_hints_without_watcher_launches(self) -> None:
        counts, sends = self.measure(legacy=False, panes=2)
        self.assertEqual(counts, [0, 0])
        for send in sends:
            self.assertIn("report_git_branch feature/new ", send)
            self.assertIn("clear_pr --tab=", send)
            self.assertIn("report_pr_action merge ", send)
            self.assertIn('--target="42"', send)


if __name__ == "__main__":
    unittest.main()
