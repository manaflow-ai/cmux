#!/usr/bin/env python3
"""Exercise real CLI output paths when their pipe consumer disappears (#5750)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import select
import socket
import subprocess
import tempfile
import threading
import unittest

from test_cli_socket_operation_deadline import FakeUnixServer

# Darwin exposes this socket option in sys/socket.h, but Python does not.
DARWIN_SO_NOSIGPIPE = 0x1022

WORKSPACE_ID = "11111111-1111-1111-1111-111111111111"
SURFACE_ID = "22222222-2222-2222-2222-222222222222"


class BrokenPipeWritesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.cli = os.environ["CMUX_CLI_BIN"]
        self.root = tempfile.TemporaryDirectory(prefix="cmux-broken-pipe-")
        self.addCleanup(self.root.cleanup)
        self.env = {
            key: value for key, value in os.environ.items()
            if not key.startswith(("CMUX_", "SENTRY_")) and key != "CODEX_HOME"
        }
        self.env.update({
            "CFFIXED_USER_HOME": self.root.name,
            "XDG_CONFIG_HOME": self.root.name,
            "CMUX_CLI_SENTRY_DISABLED": "1",
            "CMUX_CLAUDE_HOOK_SENTRY_DISABLED": "1",
        })

    def run_cli(
        self, *args: str, closed: str | None = None, socket_stream: bool = False,
    ) -> subprocess.CompletedProcess:
        outputs = {"stdout": subprocess.PIPE, "stderr": subprocess.PIPE}
        write_fd = None
        if closed:
            if socket_stream:
                reader, writer = socket.socketpair()
                read_fd, write_fd = reader.detach(), writer.detach()
            else:
                read_fd, write_fd = os.pipe()
            os.close(read_fd)
            outputs[closed] = write_fd
        try:
            return subprocess.run(
                [self.cli, *args], cwd=self.root.name, env=self.env,
                stdin=subprocess.DEVNULL, timeout=15, **outputs,
            )
        finally:
            if write_fd is not None:
                os.close(write_fd)

    @staticmethod
    def responder(method: str, result: dict):
        def serve(conn: socket.socket, _stop: threading.Event) -> None:
            conn.settimeout(5)
            with conn.makefile("rb") as stream:
                for line in stream:
                    request = json.loads(line)
                    response = {"id": request["id"], "ok": True, "result": result}
                    if request["method"] != method:
                        response = {
                            "id": request["id"], "ok": False,
                            "error": {"code": "internal_error", "message": "Unexpected test RPC"},
                        }
                    conn.sendall(json.dumps(response).encode() + b"\n")
        return serve

    def test_codex_hook_arguments_survive_closed_stdout(self) -> None:
        args = ("hooks", "codex", "inject-args")
        normal = self.run_cli(*args)
        self.assertEqual(normal.returncode, 0, normal.stderr)
        self.assertTrue(normal.stdout.endswith(b"\0"), normal.stdout)
        self.assertIn(b"hooks", normal.stdout.split(b"\0"))
        closed = self.run_cli(*args, closed="stdout")
        self.assertEqual(closed.returncode, 0, closed.stderr)
        self.assertEqual(closed.stderr, b"")

    def test_vm_prompt_survives_closed_stderr(self) -> None:
        with FakeUnixServer(self.responder("vm.cloud_prompt", {
            "prompt": "test cloud prompt", "skill_path": "/test/skill.md",
        })) as server:
            args = ("--socket", server.path, "vm", "prompt")
            normal = self.run_cli(*args)
            self.assertEqual(normal.returncode, 0, normal.stderr)
            self.assertEqual(normal.stdout, b"test cloud prompt\n")
            self.assertEqual(normal.stderr, b"skill: /test/skill.md\n")
            closed = self.run_cli(*args, closed="stderr")
            self.assertEqual(closed.returncode, 0, closed.stdout)
            self.assertEqual(closed.stdout, normal.stdout)

    def test_vault_warning_survives_closed_stderr(self) -> None:
        with FakeUnixServer(self.responder("vault.sessions", {
            "sessions": [], "errors": ["test unavailable session"],
        })) as server:
            args = ("--socket", server.path, "vault", "sessions")
            normal = self.run_cli(*args)
            self.assertEqual(normal.returncode, 0, normal.stderr)
            self.assertEqual(normal.stderr, b"warning: test unavailable session\n")
            closed = self.run_cli(*args, closed="stderr")
            self.assertEqual(closed.returncode, 0, closed.stdout)
            self.assertEqual(closed.stdout, normal.stdout)

    @staticmethod
    def recording_responder(results: dict[str, dict], seen: list[str]):
        def serve(conn: socket.socket, _stop: threading.Event) -> None:
            conn.settimeout(5)
            with conn.makefile("rb") as stream:
                for line in stream:
                    request = json.loads(line)
                    seen.append(request["method"])
                    response = {"id": request["id"], "ok": True, "result": results.get(request["method"], {})}
                    conn.sendall(json.dumps(response).encode() + b"\n")
        return serve

    def assert_notice_survives_closed_stderr(
        self, method: str, result: dict, args: tuple[str, ...], notice: bytes,
    ) -> None:
        """The command prints `notice` on stderr after `method` has succeeded.

        With the reader of stderr gone it must still finish the same way: the
        request has been delivered, so a signal exit would tell the caller to
        retry something that already happened.
        """
        seen: list[str] = []
        with FakeUnixServer(self.recording_responder({method: result}, seen)) as server:
            normal = self.run_cli("--socket", server.path, *args)
            self.assertEqual(normal.returncode, 0, normal.stderr)
            self.assertIn(notice, normal.stderr)
            self.assertEqual(seen.count(method), 1, seen)
            closed = self.run_cli("--socket", server.path, *args, closed="stderr")
            self.assertEqual(closed.returncode, 0, closed.stdout)
            self.assertEqual(closed.stdout, normal.stdout)
            self.assertEqual(seen.count(method), 2, seen)

    def test_send_paste_hint_survives_closed_stderr(self) -> None:
        self.assert_notice_survives_closed_stderr(
            "surface.send_text", {},
            ("send", "--workspace", WORKSPACE_ID, "--surface", SURFACE_ID, "--force", "line\\n" * 1024),
            b"hint: each newline was typed as Enter",
        )

    def test_paste_submit_warning_survives_closed_stderr(self) -> None:
        self.assert_notice_survives_closed_stderr(
            "terminal.paste", {"submitted": False, "submit_error": "test_reason"},
            ("paste", "--workspace", WORKSPACE_ID, "--surface", SURFACE_ID, "--submit", "--force", "text"),
            b"warning: text was pasted but the submit key was not sent (test_reason)",
        )

    def test_agent_message_notice_survives_closed_stderr(self) -> None:
        self.assert_notice_survives_closed_stderr(
            "agent.message.send",
            {"id": "m1", "recipient_workspace_title": "w", "recipient_surface_ref": "surface:1", "recipient_has_agent": False},
            ("agent", "message", "surface:1", "hello"),
            b"No agent activity seen on that surface yet.",
        )

    def test_vm_agent_updates_note_survives_closed_stderr(self) -> None:
        self.assert_notice_survives_closed_stderr(
            "vm.agent_updates_get", {"agent_updates": "image", "note": "test note"},
            ("vm", "agent-updates", "vm-test"),
            b"test note\n",
        )

    def run_cli_with_input(self, *args: str, data: bytes, closed: str | None = None) -> subprocess.CompletedProcess:
        outputs = {"stdout": subprocess.PIPE, "stderr": subprocess.PIPE}
        write_fd = None
        if closed:
            read_fd, write_fd = os.pipe()
            os.close(read_fd)
            outputs[closed] = write_fd
        try:
            return subprocess.run(
                [self.cli, *args], cwd=self.root.name, env=self.env, input=data, timeout=15, **outputs,
            )
        finally:
            if write_fd is not None:
                os.close(write_fd)

    def test_browser_repl_mcp_ends_its_session_when_stdout_closes(self) -> None:
        request = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}).encode() + b"\n"
        seen: list[str] = []
        with FakeUnixServer(self.recording_responder({}, seen)) as server:
            args = ("--socket", server.path, "browser", "repl", "mcp")
            normal = self.run_cli_with_input(*args, data=request)
            self.assertEqual(normal.returncode, 0, normal.stderr)
            self.assertEqual(json.loads(normal.stdout)["id"], 1)
            self.assertEqual(seen.count("browser.repl.reset"), 1, seen)
            # The client is gone before the first reply. The server still has
            # to reset its private session instead of leaving it to time out.
            closed = self.run_cli_with_input(*args, data=request, closed="stdout")
            self.assertEqual(closed.returncode, 0, closed.stderr)
            self.assertEqual(seen.count("browser.repl.reset"), 2, seen)

    def test_claude_inbox_wait_keeps_the_message_when_stderr_is_closed(self) -> None:
        results = {
            "agent.message.poll": {"queued": 1},
            "agent.message.claim": {"text": "test message", "lease_id": "lease-1"},
        }
        hook_input = json.dumps({"hook_event_name": "Stop"}).encode()
        self.env["CMUX_SURFACE_ID"] = SURFACE_ID
        seen: list[str] = []
        with FakeUnixServer(self.recording_responder(results, seen)) as server:
            args = ("--socket", server.path, "hooks", "claude", "inbox-wait")
            normal = self.run_cli_with_input(*args, data=hook_input)
            self.assertEqual(normal.returncode, 2, normal.stderr)
            self.assertEqual(normal.stderr, b"test message\n")
            self.assertEqual(seen.count("agent.message.ack"), 1, seen)
            # Nobody read the message, so the claim must not be acknowledged:
            # the app gives it to the next poller once the claim's lease expires.
            del seen[:]
            closed = self.run_cli_with_input(*args, data=hook_input, closed="stderr")
            self.assertEqual(closed.returncode, 0, closed.stdout)
            self.assertEqual(seen.count("agent.message.claim"), 1, seen)
            self.assertEqual(seen.count("agent.message.ack"), 0, seen)

    def test_closed_stderr_preserves_command_failure(self) -> None:
        args = ("--socket", str(Path(self.root.name) / "missing.sock"), "ping")
        normal = self.run_cli(*args)
        self.assertEqual(normal.returncode, 1, normal.stderr)
        self.assertIn(b"Socket not found", normal.stderr)
        closed = self.run_cli(*args, closed="stderr")
        self.assertEqual(closed.returncode, normal.returncode)
        self.assertEqual(closed.stdout, normal.stdout)

    def test_cloud_gate_preserves_pre_minted_config_when_disabled_or_unavailable(self) -> None:
        for status in ({"enabled": False}, {}):
            with self.subTest(status=status):
                with FakeUnixServer(self.responder("vm.feature_status", status)) as server:
                    self.env["CMUX_SOCKET_PATH"] = server.path
                    config = Path(self.root.name) / "pty.json"
                    config.write_text("invalid JSON: never dial a remote endpoint")
                    result = self.run_cli("vm-pty-connect", "--config", str(config))
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(b"Cloud Machines are temporarily unavailable", result.stderr)
                    self.assertTrue(config.exists(), "Disabled Cloud must not consume attachment credentials")

    def test_cloud_gate_allows_config_processing_when_enabled(self) -> None:
        with FakeUnixServer(self.responder("vm.feature_status", {"enabled": True})) as server:
            self.env["CMUX_SOCKET_PATH"] = server.path
            config = Path(self.root.name) / "pty.json"
            config.write_text("invalid JSON: never dial a remote endpoint")
            result = self.run_cli("vm-pty-connect", "--config", str(config))
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(config.exists(), "Enabled Cloud must reach the config reader")
            self.assertNotIn(b"Cloud Machines are temporarily unavailable", result.stderr)

    def test_socket_backed_stdout_does_not_signal(self) -> None:
        result = self.run_cli("--version", closed="stdout", socket_stream=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, b"")

    def test_socket_backed_stderr_preserves_command_failure(self) -> None:
        result = self.run_cli(
            "--socket", str(Path(self.root.name) / "missing.sock"), "ping",
            closed="stderr", socket_stream=True,
        )
        self.assertEqual(result.returncode, 1, result.stdout)

    def test_stdout_socket_options_are_not_changed_for_other_writers(self) -> None:
        reader, writer = socket.socketpair()
        with reader, writer:
            original = writer.getsockopt(socket.SOL_SOCKET, DARWIN_SO_NOSIGPIPE)
            result = subprocess.run(
                [self.cli, "--version"], cwd=self.root.name, env=self.env,
                stdin=subprocess.DEVNULL, stdout=writer, stderr=subprocess.PIPE, timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(writer.getsockopt(socket.SOL_SOCKET, DARWIN_SO_NOSIGPIPE), original)
            self.assertTrue(reader.recv(4096).startswith(b"cmux "))

    def test_consumer_closes_during_large_stdout_write(self) -> None:
        with FakeUnixServer(self.responder("vm.cloud_prompt", {"prompt": "x" * 262_144})) as server:
            with subprocess.Popen(
                [self.cli, "--socket", server.path, "vm", "prompt"],
                cwd=self.root.name, env=self.env, stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            ) as process:
                try:
                    ready, _, _ = select.select([process.stdout], [], [], 15)
                    self.assertTrue(ready, "CLI did not start writing stdout")
                    self.assertEqual(os.read(process.stdout.fileno(), 16), b"x" * 16)
                    process.stdout.close()
                    process.wait(timeout=15)
                    self.assertEqual(process.returncode, 0, process.stderr.read())
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait()

    def run_socket_disconnect(self) -> subprocess.CompletedProcess:
        def disconnect(conn: socket.socket, _stop: threading.Event) -> None:
            # Read one byte to prove a request has started, then tear down its
            # reader while a request larger than the send buffer is in flight.
            conn.settimeout(5)
            if conn.recv(1):
                conn.shutdown(socket.SHUT_RDWR)

        with FakeUnixServer(disconnect) as server:
            return self.run_cli(
                "--socket", server.path, "send",
                "--workspace", "11111111-1111-1111-1111-111111111111",
                "--surface", "22222222-2222-2222-2222-222222222222",
                "x" * 196_608,
            )

    def test_socket_peer_closes_during_request_write(self) -> None:
        result = self.run_socket_disconnect()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(b"Failed to write to socket", result.stderr)
        self.assertRegex(result.stderr, rb"errno (32|54)")

    def test_socket_disconnect_is_filtered_before_sentry_capture(self) -> None:
        # The DEBUG capture probe is downstream of classification, before SDK
        # startup. An actionable control proves an absent probe is meaningful.
        self.env.pop("CMUX_CLI_SENTRY_DISABLED")
        self.env.pop("CMUX_CLAUDE_HOOK_SENTRY_DISABLED")
        self.env["CMUX_BUNDLE_ID"] = "com.cmuxterm.app.debug.cli-pipe-regressions"
        probe = Path(self.root.name) / "capture.txt"
        self.env["CMUX_CLI_SENTRY_CAPTURE_PROBE_PATH"] = str(probe)
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]
        control = self.run_cli("--socket", f"127.0.0.1:{port}", "ping")
        self.assertEqual(control.returncode, 1, control.stderr)
        self.assertIn(b"Missing relay auth metadata", control.stderr)
        self.assertTrue(probe.exists(), "Actionable control did not reach the DEBUG capture probe")
        probe.unlink()

        result = self.run_socket_disconnect()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertRegex(result.stderr, rb"errno (32|54)")
        self.assertFalse(probe.exists(), "Expected disconnect reached Sentry capture")

    def test_child_processes_keep_default_sigpipe(self) -> None:
        for mode in ("spawn", "spawn-stderr", "exec"):
            with self.subTest(mode=mode):
                result = self.run_cli("__sigpipe-probe", mode)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout), {
                    "signal": "default", "stdout_nosigpipe": 0, "stderr_nosigpipe": 0,
                })


if __name__ == "__main__":
    unittest.main(verbosity=2)
