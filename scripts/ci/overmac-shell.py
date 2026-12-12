#!/usr/bin/env python3
"""Run one GitHub Actions shell step in an overmac GUI-instance lease.

GitHub invokes this file through a job's ``defaults.run.shell`` setting. The
lease is per step, so a cancelled step leaves no process or HOME behind after
overmacd reaps its holder.
"""
from __future__ import annotations

import http.client
import json
import os
import socket
import subprocess
import sys
import time
from urllib.parse import quote


SOCKET = os.environ.get("CMUX_OVERMAC_SOCKET", "/var/run/cmux-overmac/overmacd.sock")
POLL_SECONDS = 0.25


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


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        print("usage: overmac-shell.py SCRIPT", file=sys.stderr)
        return 2
    script = os.path.abspath(argv[0])
    if os.environ.get("CMUX_OVERMAC_EXEC") != "1":
        return direct(script)
    lease = None
    try:
        try:
            lease = call("POST", "/leases", {
                "holder_pid": os.getpid(),
                "owner": f"github:{os.environ.get('GITHUB_RUN_ID', 'local')}/{os.environ.get('GITHUB_JOB', 'step')}",
            })
        except FileNotFoundError:
            # A host with no overmacd socket (a sched-mac-asker Mac that never ran overmacd) cannot lease anything:
            # run the step directly, as a host without CMUX_OVERMAC_EXEC does, instead of failing "[Errno 2] No such
            # file or directory" at the first step (cmux-next daemon tests, run 48460096199, 2026-12-10, ultra1-cv2).
            # Read at the connect, not by a path check before it, so the lease path stays the one
            # tests/test_ci_overmac_shell.py drives through a stubbed call().
            print(f"overmac-shell: no overmacd socket at {SOCKET}; running the step directly", file=sys.stderr)
            return direct(script)
        lease_id = lease["id"]
        command = call("POST", f"/leases/{quote(lease_id, safe='')}/exec", {
            "argv": ["/bin/bash", script],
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
