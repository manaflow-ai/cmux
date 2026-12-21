#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/lib/rust-cache-env.sh and helper wiring."""
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / "scripts/cmux-next/lib/rust-cache-env.sh"
HELPERS = (
    "scripts/cmux-next/build-app-ffi.sh",
    "scripts/cmux-next/build-optchat-chief.sh",
    "scripts/cmux-next/build-mobile-host.sh",
    "scripts/cmux-next/build-screen-sharing-helper.sh",
    "scripts/cmux-next/build-acpmux.sh",
    "scripts/cmux-next/build-cmux-tui-client.sh",
)


class RustCacheEnvTest(unittest.TestCase):
    def _run_helper(self, env):
        cmd = [
            "bash", "-euo", "pipefail", "-c",
            f'source "{LIB}"; cmux_next_rust_cache_env; '
            'printf "W=%s\nI=%s\nRI=%s\n" '
            '"${RUSTC_WRAPPER:-}" "${CARGO_INCREMENTAL:-}" "${CARGO_PROFILE_RELEASE_INCREMENTAL:-}"',
        ]
        out = subprocess.check_output(cmd, env=env, text=True)
        return dict(line.split("=", 1) for line in out.splitlines() if "=" in line)

    def test_enables_kache_on_live_socket_and_disables_release_incremental(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_kache = root / "kache"
            fake_kache.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_kache.chmod(0o755)
            sock_path = root / "daemon.sock"
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(sock_path))
            srv.listen(4)
            stop = threading.Event()

            def accept_loop():
                srv.settimeout(0.2)
                while not stop.is_set():
                    try:
                        conn, _ = srv.accept()
                        conn.close()
                    except socket.timeout:
                        continue
                    except OSError:
                        break

            thr = threading.Thread(target=accept_loop, daemon=True)
            thr.start()
            try:
                base = {
                    "PATH": "/usr/bin:/bin",
                    "CMUX_KACHE_BIN": str(fake_kache),
                    "CMUX_KACHE_SOCKET": str(sock_path),
                    "CARGO_PROFILE_RELEASE_INCREMENTAL": "true",
                }
                got = self._run_helper(base)
                self.assertEqual(got["W"], str(fake_kache))
                self.assertEqual(got["I"], "0")
                self.assertEqual(got["RI"], "false")

                # Rule #0 Yield-If-Set: existing RUSTC_WRAPPER is preserved untouched.
                got_yield = self._run_helper({**base, "RUSTC_WRAPPER": "/custom/sccache"})
                self.assertEqual(got_yield["W"], "/custom/sccache")
                self.assertEqual(got_yield["RI"], "true")

                # Explicit opt-out via CMUX_RUST_CACHE=off.
                got_off = self._run_helper({**base, "CMUX_RUST_CACHE": "off"})
                self.assertEqual(got_off["W"], "")
                self.assertEqual(got_off["RI"], "true")
            finally:
                stop.set()
                srv.close()
                thr.join(timeout=2)

    def test_missing_or_dead_socket_fails_closed(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_kache = root / "kache"
            fake_kache.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_kache.chmod(0o755)
            got = self._run_helper({
                "PATH": "/usr/bin:/bin",
                "CMUX_KACHE_BIN": str(fake_kache),
                "CMUX_KACHE_SOCKET": str(root / "missing.sock"),
            })
            self.assertEqual(got["W"], "")

    def test_all_rust_helper_scripts_wire_rust_cache_env(self):
        for rel in HELPERS:
            with self.subTest(script=rel):
                text = (ROOT / rel).read_text(encoding="utf-8")
                self.assertIn("lib/rust-cache-env.sh", text)
                self.assertIn("cmux_next_rust_cache_env", text)


if __name__ == "__main__":
    unittest.main()
