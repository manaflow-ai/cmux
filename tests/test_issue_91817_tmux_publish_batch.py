#!/usr/bin/env python3
"""Regression test for issue #91817: batch tmux set-environment calls.

`_cmux_tmux_publish_cmux_environment` used to spawn one `tmux` client per
synced variable plus one per surface-scoped unset. When a default tmux server
is running, those foreground spawns add seconds to every new terminal.

These checks verify that each shell integration:
1. invokes `tmux` exactly once when publishing multiple CMUX_* variables,
2. escapes values ending in ';' so tmux does not treat them as command
   separators, and
3. round-trips all values and unsets surface-scoped keys on a real tmux server
   (when `tmux` is installed).
"""

from __future__ import annotations

import os
import shutil
import socket
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
INTEGRATION = ROOT / "Resources/shell-integration"


def shell_cases() -> list[tuple[str, Path, list[str]]]:
    cases = [
        (
            "bash",
            INTEGRATION / "cmux-bash-integration.bash",
            ["/bin/bash", "--noprofile", "--norc", "-c"],
        ),
        (
            "zsh",
            INTEGRATION / "cmux-zsh-integration.zsh",
            ["/bin/zsh", "-f", "-c"],
        ),
    ]
    fish_executable = shutil.which("fish")
    if fish_executable is not None and os.access(fish_executable, os.X_OK):
        cases.append(
            (
                "fish",
                INTEGRATION / "fish/config.fish",
                [fish_executable, "-c"],
            )
        )
    return cases


def _base_env(directory: Path, tmux_tmpdir: Path) -> dict[str, str]:
    path = os.environ.get("PATH", "/usr/bin:/bin")
    return {
        "CMUX_FISH_USER_CONFIG_ALREADY_LOADED": "1",
        "CMUX_NO_GIT_WATCH": "1",
        "CMUX_NO_PR_WATCH": "1",
        "CMUX_SHELL_INTEGRATION": "1",
        "CMUX_WORKSPACE_ID": "ws-with;semi",
        "CMUX_TAB_ID": "tab-end;",
        "CMUX_BUNDLE_ID": ";",
        "CMUX_SOCKET_PATH": r"path\;",
        "CMUXTERM_REPO_ROOT": "root;;",
        "CMUX_SURFACE_ID": "surface-should-be-unset",
        "HOME": str(directory),
        "PATH": path,
        "TERM": "xterm-256color",
        "TMUX_TMPDIR": str(tmux_tmpdir),
    }


def _mock_publish_script(shell_name: str, integration: Path, log_path: Path) -> str:
    if shell_name == "fish":
        return f"""
source "{integration}"
function tmux
    echo "CALL" >> "{log_path}"
    string join ' ' -- $argv >> "{log_path}"
end
_cmux_tmux_publish_cmux_environment
"""
    return f"""
source "{integration}"
tmux() {{
    printf 'CALL\\n%s\\n' "$*" >> "{log_path}"
}}
_cmux_tmux_publish_cmux_environment
"""


def _real_publish_script(shell_name: str, integration: Path) -> str:
    return f'source "{integration}"; _cmux_tmux_publish_cmux_environment'


class TmuxPublishBatchTests(unittest.TestCase):
    def test_single_tmux_invocation_and_semicolon_escaping(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-91817-mock-", dir="/tmp") as temp:
            directory = Path(temp)
            for shell_name, integration, argv_prefix in shell_cases():
                with self.subTest(shell=shell_name):
                    tmux_tmpdir = directory / f"{shell_name}-tmp"
                    sock_dir = tmux_tmpdir / f"tmux-{os.getuid()}"
                    sock_dir.mkdir(parents=True)
                    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                    sock.bind(str(sock_dir / "default"))
                    log_path = directory / f"{shell_name}.log"
                    try:
                        result = subprocess.run(
                            argv_prefix + [_mock_publish_script(shell_name, integration, log_path)],
                            env=_base_env(directory, tmux_tmpdir),
                            capture_output=True,
                            text=True,
                            timeout=8,
                            check=False,
                        )
                    finally:
                        sock.close()
                    self.assertEqual(
                        result.returncode,
                        0,
                        f"{shell_name} failed:\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}",
                    )
                    lines = log_path.read_text(encoding="utf-8").splitlines()
                    calls = [line for line in lines if line == "CALL"]
                    self.assertEqual(
                        len(calls),
                        1,
                        f"{shell_name} invoked tmux {len(calls)} times instead of 1:\n"
                        + "\n".join(lines),
                    )
                    joined = lines[1]
                    self.assertIn("set-environment -g CMUX_SHELL_INTEGRATION 1", joined)
                    self.assertIn(r"set-environment -g CMUX_TAB_ID tab-end\;", joined)
                    self.assertIn(r"set-environment -g CMUX_BUNDLE_ID \;", joined)
                    self.assertIn(r"set-environment -g CMUX_SOCKET_PATH path\\;", joined)
                    self.assertIn(r"set-environment -g CMUXTERM_REPO_ROOT root;\;", joined)
                    self.assertIn("set-environment -gu CMUX_SURFACE_ID", joined)
                    self.assertIn(" ; ", joined)

    @unittest.skipUnless(shutil.which("tmux"), "tmux is required for live round-trip test")
    def test_real_tmux_round_trip(self) -> None:
        tmux = shutil.which("tmux")
        assert tmux is not None
        with tempfile.TemporaryDirectory(prefix="cmux-91817-live-", dir="/tmp") as temp:
            directory = Path(temp)
            for shell_name, integration, argv_prefix in shell_cases():
                with self.subTest(shell=shell_name):
                    tmux_tmpdir = directory / f"{shell_name}-live"
                    tmux_tmpdir.mkdir(parents=True)
                    env = _base_env(directory, tmux_tmpdir)
                    server_env = {"PATH": env["PATH"], "TMUX_TMPDIR": str(tmux_tmpdir)}
                    subprocess.run(
                        [tmux, "new-session", "-d"],
                        env=server_env,
                        check=True,
                        timeout=8,
                    )
                    try:
                        # Seed a surface-scoped key globally so we confirm -gu removes it.
                        subprocess.run(
                            [tmux, "set-environment", "-g", "CMUX_SURFACE_ID", "stale"],
                            env=server_env,
                            check=True,
                            timeout=8,
                        )
                        result = subprocess.run(
                            argv_prefix + [_real_publish_script(shell_name, integration)],
                            env=env,
                            capture_output=True,
                            text=True,
                            timeout=8,
                            check=False,
                        )
                        self.assertEqual(
                            result.returncode,
                            0,
                            f"{shell_name} failed:\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}",
                        )
                        shown = subprocess.run(
                            [tmux, "show-environment", "-g"],
                            env=server_env,
                            capture_output=True,
                            text=True,
                            check=True,
                            timeout=8,
                        ).stdout
                        parsed: dict[str, str] = {}
                        for line in shown.splitlines():
                            if "=" in line:
                                key, value = line.split("=", 1)
                                parsed[key] = value
                        self.assertEqual(parsed.get("CMUX_SHELL_INTEGRATION"), "1")
                        self.assertEqual(parsed.get("CMUX_WORKSPACE_ID"), "ws-with;semi")
                        self.assertEqual(parsed.get("CMUX_TAB_ID"), "tab-end;")
                        self.assertEqual(parsed.get("CMUX_BUNDLE_ID"), ";")
                        self.assertEqual(parsed.get("CMUX_SOCKET_PATH"), r"path\;")
                        self.assertEqual(parsed.get("CMUXTERM_REPO_ROOT"), "root;;")
                        self.assertNotIn("CMUX_SURFACE_ID", parsed)
                    finally:
                        subprocess.run(
                            [tmux, "kill-server"],
                            env=server_env,
                            check=False,
                            timeout=8,
                            capture_output=True,
                        )


if __name__ == "__main__":
    unittest.main()
