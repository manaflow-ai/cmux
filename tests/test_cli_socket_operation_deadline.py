#!/usr/bin/env python3
"""Regression tests for CLI Unix socket waits against fake servers."""

from __future__ import annotations

import glob
import json
import os
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import uuid
from collections.abc import Callable
from dataclasses import dataclass
from fake_socket_env import cli_environment


@dataclass(frozen=True)
class RunResult:
    returncode: int
    stdout: str
    stderr: str
    elapsed: float


def output_text(value: str | bytes | None) -> str:
    if value is None:
        return ""
    if isinstance(value, bytes):
        return value.decode(errors="replace")
    return value


def resolve_cmux_cli() -> str:
    explicit = os.environ.get("CMUX_CLI_BIN") or os.environ.get("CMUX_CLI")
    if explicit and os.path.exists(explicit) and os.access(explicit, os.X_OK):
        return explicit

    candidates: list[str] = []
    candidates.extend(glob.glob(os.path.expanduser("~/Library/Developer/Xcode/DerivedData/*/Build/Products/Debug/cmux")))
    candidates.extend(glob.glob("/tmp/cmux-*/Build/Products/Debug/cmux"))
    candidates = [path for path in candidates if os.path.exists(path) and os.access(path, os.X_OK)]
    if candidates:
        candidates.sort(key=os.path.getmtime, reverse=True)
        return candidates[0]

    in_path = shutil.which("cmux")
    if in_path:
        return in_path

    raise RuntimeError("Unable to find cmux CLI binary. Set CMUX_CLI_BIN.")


class FakeUnixServer:
    def __init__(self, handler: Callable[[socket.socket, threading.Event], None]) -> None:
        self.handler = handler
        self.stop_event = threading.Event()
        self.ready_event = threading.Event()
        self.root = tempfile.TemporaryDirectory(prefix="cmuxsock-", dir="/tmp")
        self.path = os.path.join(self.root.name, f"s-{uuid.uuid4().hex[:8]}.sock")
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.server: socket.socket | None = None

    def __enter__(self) -> "FakeUnixServer":
        self.thread.start()
        if not self.ready_event.wait(timeout=2.0):
            raise RuntimeError("fake Unix server did not become ready")
        return self

    def __exit__(self, _exc_type: object, _exc: object, _tb: object) -> None:
        self.stop_event.set()
        if self.server is not None:
            self.server.close()
        self.thread.join(timeout=2.0)
        self.root.cleanup()

    def _serve(self) -> None:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            self.server = server
            server.bind(self.path)
            server.listen(8)
            server.settimeout(0.1)
            self.ready_event.set()
            while not self.stop_event.is_set():
                try:
                    conn, _ = server.accept()
                except socket.timeout:
                    continue
                except OSError:
                    return
                threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn: socket.socket) -> None:
        with conn:
            self.handler(conn, self.stop_event)


class FakeTCPRelay:
    def __init__(self, handler: Callable[[socket.socket, threading.Event], None]) -> None:
        self.handler = handler
        self.stop_event = threading.Event()
        self.ready_event = threading.Event()
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.server: socket.socket | None = None
        self.endpoint = ""

    def __enter__(self) -> "FakeTCPRelay":
        self.thread.start()
        if not self.ready_event.wait(timeout=2.0):
            raise RuntimeError("fake TCP relay did not become ready")
        return self

    def __exit__(self, _exc_type: object, _exc: object, _tb: object) -> None:
        self.stop_event.set()
        if self.server is not None:
            self.server.close()
        self.thread.join(timeout=2.0)

    def _serve(self) -> None:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as server:
            self.server = server
            server.bind(("127.0.0.1", 0))
            server.listen(1)
            server.settimeout(0.1)
            self.endpoint = f"127.0.0.1:{server.getsockname()[1]}"
            self.ready_event.set()
            while not self.stop_event.is_set():
                try:
                    conn, _ = server.accept()
                except socket.timeout:
                    continue
                except OSError:
                    return
                self.handler(conn, self.stop_event)
                return


def read_one_command(conn: socket.socket, stop_event: threading.Event) -> bytes:
    conn.settimeout(0.1)
    chunks: list[bytes] = []
    while not stop_event.is_set():
        try:
            chunk = conn.recv(4096)
        except socket.timeout:
            continue
        if not chunk:
            break
        chunks.append(chunk)
        if b"\n" in chunk:
            break
    return b"".join(chunks)


def no_reply_handler(conn: socket.socket, stop_event: threading.Event) -> None:
    read_one_command(conn, stop_event)
    stop_event.wait(timeout=1.0)


def slowly_drain_request_handler(conn: socket.socket, stop_event: threading.Event) -> None:
    conn.settimeout(0.1)
    while not stop_event.wait(timeout=0.05):
        try:
            chunk = conn.recv(8192)
        except socket.timeout:
            continue
        if not chunk or b"\n" in chunk:
            return


def pong_handler(conn: socket.socket, stop_event: threading.Event) -> None:
    command = read_one_command(conn, stop_event)
    if command.startswith(b"ping\n"):
        conn.sendall(b"PONG\n")
        stop_event.wait(timeout=1.0)


def close_after_accept_handler(conn: socket.socket, _stop_event: threading.Event) -> None:
    conn.close()


def close_after_command_handler(conn: socket.socket, stop_event: threading.Event) -> None:
    read_one_command(conn, stop_event)
    conn.close()


def delayed_attach_handler(conn: socket.socket, stop_event: threading.Event) -> None:
    request = json.loads(read_one_command(conn, stop_event))
    if request.get("method") != "remote.tmux.window":
        return
    # Deliberately exceed the ordinary 0.2-second RPC limit. The attach owns
    # its inactivity deadline, so only its eventual result ends this wait.
    if stop_event.wait(timeout=0.6):
        return
    response = {"id": request["id"], "ok": True, "result": {"mirrored": True}}
    conn.sendall(json.dumps(response).encode() + b"\n")


def slow_rpc_attach_handler(conn: socket.socket, stop_event: threading.Event) -> None:
    request = json.loads(read_one_command(conn, stop_event))
    if request.get("method") != "remote.tmux.attach":
        return
    # Past the CLI's ordinary 15-second default: an attach that waited out a security-key
    # login answers this late, and the caller must still hear it.
    if stop_event.wait(timeout=16.0):
        return
    response = {"id": request["id"], "ok": True, "result": {"surface_id": "attached"}}
    conn.sendall(json.dumps(response).encode() + b"\n")


def capabilities_response_handler(conn: socket.socket, stop_event: threading.Event) -> None:
    command = read_one_command(conn, stop_event)
    try:
        request = json.loads(command.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return
    if not isinstance(request, dict) or request.get("method") != "system.capabilities":
        return
    conn.sendall(
        b'{"id":' + json.dumps(request.get("id")).encode() + b','
        b'"ok":true,"result":{"socket_path":"/tmp/cmux.sock","protocol":"cmux-socket",'
        b'"access_mode":"cmuxOnly","version":"test","methods":["zeta","alpha"]}}\n'
    )


def trickle_relay_challenge_handler(conn: socket.socket, stop_event: threading.Event) -> None:
    with conn:
        challenge = (
            b'{"protocol":"cmux-relay-auth","version":1,'
            b'"relay_id":"deadline-test","nonce":"slow"}\n'
        )
        for byte in challenge:
            if stop_event.is_set():
                return
            try:
                conn.sendall(bytes([byte]))
            except OSError:
                return
            time.sleep(0.01)
        if not read_one_command(conn, stop_event):
            return
        conn.sendall(b'{"ok":true}\n')
        if read_one_command(conn, stop_event).startswith(b"ping\n"):
            conn.sendall(b"PONG\n")


def run_cli(
    cli_path: str,
    socket_path: str,
    timeout: float = 3.0,
    args: tuple[str, ...] = ("ping",),
    response_timeout: str | None = "0.2",
) -> RunResult:
    env = cli_environment(socket_path)
    env.pop("CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC", None)
    if response_timeout is not None:
        env["CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC"] = response_timeout
    env["CMUX_CLI_SENTRY_DISABLED"] = "1"
    env["CMUX_CLAUDE_HOOK_SENTRY_DISABLED"] = "1"
    if socket_path.startswith("127.0.0.1:"):
        env["CMUX_RELAY_ID"] = "deadline-test"
        env["CMUX_RELAY_TOKEN"] = "11" * 32
    started = time.monotonic()
    try:
        proc = subprocess.run(
            [cli_path, "--socket", socket_path, *args],
            text=True,
            capture_output=True,
            check=False,
            timeout=timeout,
            env=env,
        )
    except subprocess.TimeoutExpired as exc:
        stderr = output_text(exc.stderr)
        stderr = f"{stderr}\nHarness timeout expired after {timeout:.1f}s".lstrip()
        return RunResult(
            returncode=124,
            stdout=output_text(exc.stdout),
            stderr=stderr,
            elapsed=time.monotonic() - started,
        )
    return RunResult(
        returncode=proc.returncode,
        stdout=proc.stdout,
        stderr=proc.stderr,
        elapsed=time.monotonic() - started,
    )


def main() -> int:
    try:
        cli_path = resolve_cmux_cli()
    except Exception as exc:
        print(f"FAIL: {exc}")
        return 1

    failures: list[str] = []

    try:
        with FakeUnixServer(pong_handler) as server:
            result = run_cli(cli_path, server.path)
            if result.returncode != 0 or result.stdout != "PONG\n":
                failures.append(
                    f"ping fixture failed: rc={result.returncode} stdout={result.stdout!r} stderr={result.stderr!r}"
                )

        with FakeUnixServer(no_reply_handler) as server:
            result = run_cli(cli_path, server.path)
            merged = f"{result.stdout}\n{result.stderr}"
            if result.returncode == 0:
                failures.append("no-reply socket unexpectedly succeeded")
            if "Command timed out" not in merged:
                failures.append(f"no-reply socket did not surface timeout: {merged!r}")
            if result.elapsed > 1.5:
                failures.append(f"no-reply socket took too long: {result.elapsed:.3f}s")

        attach_args = ("--json", "ssh-tmux", "--new-window", "deadline-fixture")
        with FakeUnixServer(delayed_attach_handler) as server:
            result = run_cli(cli_path, server.path, args=attach_args)
            if result.returncode != 0 or json.loads(result.stdout).get("mirrored") is not True:
                failures.append(
                    f"attach did not wait for its result: rc={result.returncode} "
                    f"stdout={result.stdout!r} stderr={result.stderr!r}"
                )

        rpc_attach_args = ("rpc", "remote.tmux.attach", '{"host":"fixture","session":"work"}')
        with FakeUnixServer(slow_rpc_attach_handler) as server:
            result = run_cli(cli_path, server.path, timeout=30.0, args=rpc_attach_args, response_timeout=None)
            if result.returncode != 0 or "attached" not in result.stdout:
                failures.append(
                    f"rpc remote.tmux.attach gave up before a slow attach answered: rc={result.returncode} "
                    f"elapsed={result.elapsed:.1f}s stdout={result.stdout!r} stderr={result.stderr!r}"
                )
        with FakeUnixServer(slow_rpc_attach_handler) as server:
            result = run_cli(cli_path, server.path, args=rpc_attach_args)
            # Well short of the fixture's 16-second answer: the explicit 0.2 seconds won.
            if result.returncode == 0 or result.elapsed > 10.0:
                failures.append(
                    f"rpc remote.tmux.attach ignored an explicit response timeout: rc={result.returncode} "
                    f"elapsed={result.elapsed:.1f}s"
                )

        with FakeUnixServer(close_after_command_handler) as server:
            result = run_cli(cli_path, server.path, args=attach_args)
            if result.returncode == 0 or "Socket closed before reply" not in result.stderr:
                failures.append(f"attach did not end on peer closure: {result!r}")

        large_text = "x" * (256 * 1024)
        with FakeUnixServer(slowly_drain_request_handler) as server:
            result = run_cli(
                cli_path,
                server.path,
                timeout=1.5,
                args=(
                    "send",
                    "--workspace",
                    "11111111-1111-1111-1111-111111111111",
                    "--surface",
                    "22222222-2222-2222-2222-222222222222",
                    large_text,
                ),
            )
            merged = f"{result.stdout}\n{result.stderr}"
            if result.returncode == 0:
                failures.append("slowly drained large request unexpectedly succeeded")
            if "Command timed out" not in merged:
                failures.append(f"slowly drained large request did not surface timeout: {merged!r}")
            if result.elapsed > 0.8:
                failures.append(
                    "slowly drained large request exceeded one total operation deadline: "
                    f"{result.elapsed:.3f}s"
                )

        with FakeTCPRelay(trickle_relay_challenge_handler) as relay:
            result = run_cli(cli_path, relay.endpoint)
            merged = f"{result.stdout}\n{result.stderr}"
            if result.returncode == 0:
                failures.append("trickled relay authentication unexpectedly succeeded")
            if "timed out" not in merged.lower():
                failures.append(f"trickled relay authentication did not surface timeout: {merged!r}")
            if result.elapsed > 0.7:
                failures.append(f"trickled relay authentication exceeded its deadline: {result.elapsed:.3f}s")

        with FakeUnixServer(close_after_command_handler) as server:
            result = run_cli(cli_path, server.path, args=("capabilities",))
            merged = f"{result.stdout}\n{result.stderr}"
            if result.returncode == 0:
                failures.append("EOF-before-v2-reply socket unexpectedly succeeded")
            if "Socket closed before reply" not in merged:
                failures.append(f"EOF-before-v2-reply socket did not surface socket closure: {merged!r}")

        for index in range(8):
            with FakeUnixServer(capabilities_response_handler) as server:
                result = run_cli(cli_path, server.path, args=("capabilities",))
            if result.returncode != 0:
                failures.append(
                    f"capabilities sorted-key run {index} failed: "
                    f"rc={result.returncode} stdout={result.stdout!r} stderr={result.stderr!r}"
                )
                break
            try:
                top_level_pairs = json.loads(result.stdout, object_pairs_hook=list)
            except json.JSONDecodeError as exc:
                failures.append(f"capabilities sorted-key run {index} emitted invalid JSON: {exc}: {result.stdout!r}")
                break
            if not isinstance(top_level_pairs, list):
                failures.append(
                    f"capabilities sorted-key run {index} top-level was not a JSON object: {result.stdout!r}"
                )
                break
            if not all(
                isinstance(pair, (list, tuple)) and len(pair) == 2 and isinstance(pair[0], str)
                for pair in top_level_pairs
            ):
                failures.append(
                    f"capabilities sorted-key run {index} top-level pairs were malformed: {top_level_pairs!r}"
                )
                break
            top_level_keys = [key for key, _ in top_level_pairs]
            expected_keys = ["access_mode", "methods", "protocol", "socket_path", "version"]
            if top_level_keys != expected_keys:
                failures.append(
                    f"capabilities sorted-key run {index} emitted unstable key order: "
                    f"{top_level_keys!r}\nstdout={result.stdout!r}"
                )
                break

        expected_closed_peer_errors = (
            "Failed to write to socket",
            "Socket read error",
            "Socket closed before reply",
            "Socket closed before complete reply",
            "Command timed out",
            "Failed to connect",
        )
        with FakeUnixServer(close_after_accept_handler) as server:
            for index in range(20):
                result = run_cli(cli_path, server.path)
                merged = f"{result.stdout}\n{result.stderr}"
                if result.returncode < 0:
                    failures.append(f"closed peer run {index} terminated by signal: rc={result.returncode}")
                    break
                if result.returncode == 0:
                    failures.append(f"closed peer run {index} unexpectedly succeeded: stdout={result.stdout!r}")
                    break
                if not any(token in merged for token in expected_closed_peer_errors):
                    failures.append(
                        f"closed peer run {index} returned an unexpected error: "
                        f"rc={result.returncode} stdout={result.stdout!r} stderr={result.stderr!r}"
                    )
                    break
    except Exception as exc:
        failures.append(f"test harness raised {type(exc).__name__}: {exc}")

    if failures:
        print("FAIL: CLI socket operation deadline regressions failed")
        for failure in failures:
            print(f"- {failure}")
        return 1

    print("PASS: CLI socket operations are bounded and survive closed peers")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
