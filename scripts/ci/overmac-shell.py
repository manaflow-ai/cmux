#!/usr/bin/env python3
"""Run one GitHub Actions shell step in an isolated GUI world or overmac lease.

GitHub invokes this file through a job's ``defaults.run.shell`` setting.
Backends (selected via ``--backend`` or ``CMUX_GUI_BACKEND``):

- ``auto`` (default): use ``overmac`` when ``CMUX_OVERMAC_EXEC=1``, else ``direct``.
- ``overmac``: lease an isolated HOME via ``overmacd`` (default ``home_quota_gb=0``,
  a plain directory instead of a 4 GB hdiutil sparseimage), falling back cleanly if
  the socket is missing, refused, or unreadable. Set CMUX_GUI_BACKEND_FALLBACK
  to direct (default), host-world, or fail to require a working lease.
- ``host-world``: zero-VM, zero-overmacd, zero-hdiutil isolated ephemeral HOME/TMPDIR/XDG
  world with process-group teardown on exit.
- ``direct``: run ``/bin/bash SCRIPT`` directly.
"""
from __future__ import annotations

import http.client
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from typing import Callable
from urllib.parse import quote


SOCKET = os.environ.get("CMUX_OVERMAC_SOCKET", "/var/run/cmux-overmac/overmacd.sock")
POLL_SECONDS = 0.25
VALID_BACKENDS = frozenset({"auto", "overmac", "host-world", "direct"})


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path: str):
        super().__init__("overmacd", timeout=30)
        self.path = path

    def connect(self) -> None:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self.path)
        self.sock = sock


def call(method: str, path: str, body: dict | None = None) -> dict:
    conn = UnixHTTP(SOCKET)
    try:
        encoded = json.dumps(body).encode() if body is not None else None
        headers = {"Content-Type": "application/json"} if encoded is not None else {}
        conn.request(method, path, encoded, headers)
        response = conn.getresponse()
        raw = response.read()
    finally:
        conn.close()
    if response.status >= 300:
        raise RuntimeError(f"overmacd {method} {path}: HTTP {response.status}: {raw[:400].decode(errors='replace')}")
    return json.loads(raw) if raw.strip() else {}


def direct(script: str) -> int:
    return subprocess.run(["/bin/bash", script], check=False).returncode


def host_world(script: str) -> int:
    """Run a disposable world and turn runner cancellation into bounded cleanup."""
    cancelled = None

    def on_cancel(signum, _frame):
        # Do not raise here: cancellation can arrive before Popen returns its PID.
        nonlocal cancelled
        if cancelled is None:
            cancelled = signum

    previous_handlers = {}
    try:
        for sig in (signal.SIGINT, signal.SIGTERM):
            previous_handlers[sig] = signal.signal(sig, on_cancel)
        returncode = run_host_world(script, lambda: cancelled is not None)
    finally:
        for sig, handler in previous_handlers.items():
            signal.signal(sig, handler)
    return 128 + cancelled if cancelled is not None else returncode


def run_host_world(script: str, cancelled: Callable[[], bool]) -> int:
    """Run script in an ephemeral isolated HOME/TMPDIR/XDG world without a VM or overmacd."""
    world = tempfile.mkdtemp(prefix="cmux-host-world-")
    home = os.path.join(world, "home")
    tmpdir = os.path.join(home, "tmp")
    # All per-user writable XDG roots must belong to this world, including
    # inherited runtime/data/state overrides from the CI worker.
    xdg_dirs = {
        "XDG_CONFIG_HOME": os.path.join(home, ".config"),
        "XDG_CACHE_HOME": os.path.join(home, ".cache"),
        "XDG_DATA_HOME": os.path.join(home, ".local", "share"),
        "XDG_STATE_HOME": os.path.join(home, ".local", "state"),
        "XDG_RUNTIME_DIR": os.path.join(world, "run"),
    }
    for path in (home, tmpdir, *xdg_dirs.values()):
        os.makedirs(path, mode=0o700, exist_ok=True)
    env = dict(os.environ)
    env.update({
        "HOME": home,
        "TMPDIR": tmpdir + "/",
        "CMUX_GUI_WORLD_DIR": world,
        **xdg_dirs,
    })
    proc = None
    try:
        if cancelled():
            return 1
        proc = subprocess.Popen(["/bin/bash", script], env=env, start_new_session=True)
        while not cancelled():
            try:
                return proc.wait(timeout=0.05)
            except subprocess.TimeoutExpired:
                pass
        return 1
    finally:
        try:
            if proc is not None:
                for sig in (signal.SIGTERM, signal.SIGKILL):
                    try:
                        os.killpg(proc.pid, sig)
                    except OSError:
                        break
                # Cancellation can leave the direct child unreaped.
                if proc.returncode is None:
                    proc.wait(timeout=5)
        finally:
            shutil.rmtree(world, ignore_errors=True)


def home_quota_gb() -> int:
    raw = os.environ.get("CMUX_OVERMAC_HOME_QUOTA_GB", "").strip()
    if not raw:
        # Plain directory lease (0): avoids per-step hdiutil create/attach/detach
        # latency (~17s/step) and 4 GB sparseimage ENOSPC / Resource busy flakes.
        return 0
    val = int(raw)
    if val < 0:
        raise ValueError(f"CMUX_OVERMAC_HOME_QUOTA_GB must be >= 0, got {val}")
    return val


def parse_args(argv: list[str]) -> tuple[str | None, str]:
    backend = None
    rest = list(argv)
    if len(rest) >= 2 and rest[0] == "--backend":
        backend = rest[1]
        rest = rest[2:]
    elif len(rest) >= 1 and rest[0].startswith("--backend="):
        backend = rest[0].split("=", 1)[1]
        rest = rest[1:]
    if len(rest) != 1:
        raise ValueError("usage: overmac-shell.py [--backend auto|overmac|host-world|direct] SCRIPT")
    return backend, os.path.abspath(rest[0])


def resolve_backend(cli_backend: str | None) -> str:
    backend = (cli_backend or os.environ.get("CMUX_GUI_BACKEND") or "auto").strip().lower()
    if backend not in VALID_BACKENDS:
        raise ValueError(f"unsupported backend {backend!r} (want one of {', '.join(sorted(VALID_BACKENDS))})")
    if backend == "auto":
        return "overmac" if os.environ.get("CMUX_OVERMAC_EXEC") == "1" else "direct"
    return backend


def fallback_step(script: str, reason: str) -> int:
    fb = os.environ.get("CMUX_GUI_BACKEND_FALLBACK", "").strip().lower() or "direct"
    if fb == "host-world":
        print(f"overmac-shell: {reason}; running the step in an isolated host-world", file=sys.stderr)
        return host_world(script)
    if fb == "direct":
        print(f"overmac-shell: {reason}; running the step directly", file=sys.stderr)
        return direct(script)
    if fb == "fail":
        print(f"overmac-shell: {reason}; fallback disabled", file=sys.stderr)
        return 1
    print(f"overmac-shell: unsupported CMUX_GUI_BACKEND_FALLBACK {fb!r} (want direct, host-world or fail)", file=sys.stderr)
    return 2


def step_argv(script: str) -> list[str]:
    job_path = os.environ.get("PATH")
    assignments = [f"PATH={job_path}"] if job_path else []
    # The lease HOME is empty, so rustup/cargo find no toolchain there ("no active toolchain", or a download per
    # step): point them at the runner user's homes, unless the job already chose.
    runner_home = os.environ.get("HOME", "")
    for var, sub in (("RUSTUP_HOME", ".rustup"), ("CARGO_HOME", ".cargo")):
        home_dir = os.path.join(runner_home, sub)
        if runner_home and not os.environ.get(var) and os.path.isdir(home_dir):
            assignments.append(f"{var}={home_dir}")
    if assignments:
        return ["/usr/bin/env", *assignments, "/bin/bash", script]
    return ["/bin/bash", script]


def main(argv: list[str]) -> int:
    try:
        cli_backend, script = parse_args(argv)
        backend = resolve_backend(cli_backend)
    except ValueError as error:
        print(str(error), file=sys.stderr)
        return 2
    if backend == "direct":
        return direct(script)
    if backend == "host-world":
        return host_world(script)
    lease = None
    try:
        try:
            lease = call("POST", "/leases", {
                "holder_pid": os.getpid(),
                "owner": f"github:{os.environ.get('GITHUB_RUN_ID', 'local')}/{os.environ.get('GITHUB_JOB', 'step')}",
                "home_quota_gb": home_quota_gb(),
            })
        except (FileNotFoundError, ConnectionRefusedError, PermissionError) as error:
            # A host with no live overmacd socket (e.g. sched-mac-asker Mac that never ran overmacd,
            # or a stale socket during daemon restart) cannot lease anything: fall back cleanly
            # instead of failing at the first step (cmux-next daemon tests, run 48460096199).
            return fallback_step(script, f"overmacd socket unavailable at {SOCKET} ({error})")
        lease_id = lease["id"]
        command = call("POST", f"/leases/{quote(lease_id, safe='')}/exec", {
            # The lease daemon forces a system PATH and drops the request PATH ("rustup: command not found", exit 127):
            # re-apply the job PATH inside the lease.
            "argv": step_argv(script),
            "cwd": os.getcwd(),
            "env": dict(os.environ),
        })
        offset = 0
        while True:
            status = call("GET", f"/leases/{quote(lease_id, safe='')}/exec/{quote(command['id'], safe='')}?offset={offset}")
            output = status.get("output", "")
            if output:
                sys.stdout.write(output)
                sys.stdout.flush()
            offset = int(status.get("offset", offset))
            if status.get("done"):
                return int(status.get("exit_code", 1))
            time.sleep(POLL_SECONDS)
    except (OSError, KeyError, RuntimeError, ValueError) as error:
        print(f"overmac-shell: {error}", file=sys.stderr)
        return 1
    finally:
        if lease and lease.get("id"):
            try:
                call("DELETE", f"/leases/{quote(lease['id'], safe='')}")
            except (OSError, RuntimeError, ValueError):
                pass


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
