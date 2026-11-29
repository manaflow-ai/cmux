#!/usr/bin/env python3
"""scripts/cmux-vmd/patch-reboot.sh reboots a cmux-vmd host for a kernel patch only once every machine is on disk.

Driven against a fake daemon (the /v1/host, /v1/host/drain and /v1/host/undrain shapes of cmux-vmd's server.rs) with
`systemctl` stubbed, so no case here reboots anything: a due reboot with a clean drain reboots; a drain that leaves a
machine in memory undrains and does not reboot; no reboot due touches nothing.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-vmd/patch-reboot.sh"


class FakeVmd:
    def __init__(self, drain_reply: dict) -> None:
        self.calls: list[str] = []
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_a) -> None:
                pass

            def reply(self, body: dict) -> None:
                data = json.dumps(body).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self) -> None:
                fake.calls.append(f"GET {self.path}")
                self.reply({"host": {"machines": {"running": 2, "paused_in_memory": 1, "paused_on_disk": 0}}})

            def do_POST(self) -> None:
                n = int(self.headers.get("Content-Length") or 0)
                self.rfile.read(n)
                fake.calls.append(f"POST {self.path}")
                if self.path == "/v1/host/drain":
                    self.reply({"host": drain_reply})
                else:
                    self.reply({"host": {"draining": False}})

        self.server = HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}"

    def close(self) -> None:
        self.server.shutdown()


CLEAN = {"draining": True, "written_to_disk": ["vm-a", "vm-b", "vm-c"], "failed": {}, "in_memory": 0,
         "on_disk": 3, "reserved_mib": 0, "drain_ms": 900}
STUCK = dict(CLEAN, failed={"vm-c": "snapshot failed"}, in_memory=1)


class PatchRebootTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.log = self.tmp / "systemctl.log"
        for name in ("systemctl", "sync"):
            stub = self.bin / name
            stub.write_text(f'#!/bin/sh\necho "{name} $*" >> "{self.log}"\n')
            stub.chmod(0o755)
        self.token = self.tmp / "token"
        self.token.write_text("t0ken-for-the-fake-daemon\n")
        self.boot = self.tmp / "boot"
        self.boot.mkdir()

    def run_script(self, fake: FakeVmd, *args: str, flag: bool = False, kernels: tuple[str, ...] = ()) -> subprocess.CompletedProcess:
        for k in kernels:
            (self.boot / f"vmlinuz-{k}").write_text("")
        flag_file = self.tmp / "reboot-required"
        if flag:
            flag_file.write_text("*** System restart required ***\n")
        env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", REBOOT_REQUIRED_FILE=str(flag_file),
                   BOOT_DIR=str(self.boot), RUNNING_KERNEL="6.8.0-40-generic")
        return subprocess.run(["bash", str(SCRIPT), "--url", fake.url, "--token-file", str(self.token), *args],
                              env=env, capture_output=True, text=True, timeout=60)

    def rebooted(self) -> bool:
        return self.log.exists() and "systemctl reboot" in self.log.read_text()

    def test_clean_drain_reboots(self) -> None:
        fake = FakeVmd(CLEAN)
        try:
            r = self.run_script(fake, flag=True)
        finally:
            fake.close()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("POST /v1/host/drain", fake.calls)
        self.assertNotIn("POST /v1/host/undrain", fake.calls)
        self.assertTrue(self.rebooted(), r.stdout)

    def test_newer_kernel_alone_makes_a_reboot_due(self) -> None:
        fake = FakeVmd(CLEAN)
        try:
            r = self.run_script(fake, kernels=("6.8.0-40-generic", "6.8.0-51-generic"))
        finally:
            fake.close()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("kernel 6.8.0-51-generic installed", r.stdout)
        self.assertTrue(self.rebooted())

    def test_incomplete_drain_undrains_and_keeps_the_host_up(self) -> None:
        fake = FakeVmd(STUCK)
        try:
            r = self.run_script(fake, flag=True)
        finally:
            fake.close()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("POST /v1/host/undrain", fake.calls)
        self.assertFalse(self.rebooted())

    def test_undrain_after_the_reboot_only_undrains(self) -> None:
        fake = FakeVmd(CLEAN)
        try:
            r = self.run_script(fake, "--undrain", flag=True)
        finally:
            fake.close()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("POST /v1/host/undrain", fake.calls)
        self.assertNotIn("POST /v1/host/drain", fake.calls)
        self.assertFalse(self.rebooted())

    def test_nothing_due_touches_nothing(self) -> None:
        fake = FakeVmd(CLEAN)
        try:
            r = self.run_script(fake, kernels=("6.8.0-40-generic",))
        finally:
            fake.close()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(fake.calls, [])
        self.assertFalse(self.rebooted())

    def test_dry_run_drains_nothing(self) -> None:
        fake = FakeVmd(CLEAN)
        try:
            r = self.run_script(fake, "--dry-run", flag=True)
        finally:
            fake.close()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(fake.calls, ["GET /v1/host"])
        self.assertIn("would drain 3 machine(s)", r.stdout)
        self.assertFalse(self.rebooted())


if __name__ == "__main__":
    unittest.main()
