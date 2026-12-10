#!/usr/bin/env python3
"""rust-live.py builds through the host's kache daemon when this account owns it (a fleet Mac's, from cmuxterm-hq
mac-kache-install.sh), ahead of sccache, and skips it when the socket is missing or another account's: kache refuses
a connection from another local user. A listening unix socket and a stub binary play the daemon."""
import importlib.util
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("rust_live", ROOT / "scripts/cmux-next/rust-live.py")
rust_live = importlib.util.module_from_spec(spec)
sys.modules["rust_live"] = rust_live
spec.loader.exec_module(rust_live)


class HostKacheTest(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="rlk", dir="/tmp"))  # a unix socket path is capped at 104 bytes
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.bin = self.dir / "kache"
        self.bin.write_text("#!/bin/sh\n")
        self.bin.chmod(0o755)
        self.sock = self.dir / "daemon.sock"
        for name, value in (("KACHE_BIN", str(self.bin)), ("KACHE_SOCKET", str(self.sock))):
            old = getattr(rust_live, name)
            setattr(rust_live, name, value)
            self.addCleanup(setattr, rust_live, name, old)

    def listen(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.bind(str(self.sock))
        s.listen(1)
        self.addCleanup(s.close)

    def test_own_daemon_is_used(self):
        self.listen()
        self.assertTrue(rust_live.host_kache())

    def test_no_socket_or_binary_is_not(self):
        self.assertFalse(rust_live.host_kache())
        self.listen()
        self.bin.chmod(0o644)
        self.assertFalse(rust_live.host_kache())

    def test_shell_line_picks_kache_only_for_its_own_socket(self):
        self.listen()
        sh = (f"[ -z \"$RUSTC_WRAPPER\" ] && [ -x {self.bin} ] && [ -S {self.sock} ] && [ -O {self.sock} ] "
              f"&& export RUSTC_WRAPPER={self.bin}; ")
        self.assertEqual(rust_live.KACHE_SH.replace("/opt/kache/kache", str(self.bin))
                         .replace("/var/run/kache/daemon.sock", str(self.sock)), sh)
        env = {k: v for k, v in os.environ.items() if k != "RUSTC_WRAPPER"}
        out = subprocess.run(["bash", "-c", sh + 'printf %s "$RUSTC_WRAPPER"'], env=env, capture_output=True, text=True)
        self.assertEqual(out.stdout, str(self.bin))
        out = subprocess.run(["bash", "-c", sh + 'printf %s "$RUSTC_WRAPPER"'], env=dict(env, RUSTC_WRAPPER="mine"),
                             capture_output=True, text=True)
        self.assertEqual(out.stdout, "mine")


if __name__ == "__main__":
    unittest.main()
