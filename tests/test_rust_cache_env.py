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
    "scripts/cmux-next/build-layout-reducer-ffi.sh",
    "scripts/cmux-next/build-rd-ffi.sh",
    "scripts/cmux-next/build-cmux-remote-dev.sh",
    "scripts/cmux-next/build-action-catalog-linux.sh",
    "scripts/build-diff-sidecar.sh",
    "scripts/ios-ffi-bindings.sh",
)


class RustCacheEnvTest(unittest.TestCase):
    def _run_helper(self, env):
        cmd = [
            "bash", "-euo", "pipefail", "-c",
            f'source "{LIB}"; cmux_next_rust_cache_env; '
            'printf "W=%s\nI=%s\nDI=%s\nRI=%s\nTI=%s\nBI=%s\n" '
            '"${RUSTC_WRAPPER:-}" "${CARGO_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_DEV_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_RELEASE_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_TEST_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_BENCH_INCREMENTAL:-}"',
        ]
        out = subprocess.check_output(cmd, env=env, text=True)
        return dict(line.split("=", 1) for line in out.splitlines() if "=" in line)

    def test_enables_kache_on_live_socket_and_disables_all_profile_incremental(self):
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
                    "CARGO_PROFILE_DEV_INCREMENTAL": "true",
                    "CARGO_PROFILE_RELEASE_INCREMENTAL": "true",
                    "CARGO_PROFILE_TEST_INCREMENTAL": "true",
                    "CARGO_PROFILE_BENCH_INCREMENTAL": "true",
                }
                got = self._run_helper(base)
                self.assertEqual(got["W"], str(fake_kache))
                self.assertEqual(got["I"], "0")
                self.assertEqual(got["DI"], "false")
                self.assertEqual(got["RI"], "false")
                self.assertEqual(got["TI"], "false")
                self.assertEqual(got["BI"], "false")

                # Rule #0 Yield-If-Set with active cache wrapper (sccache/kache):
                # RUSTC_WRAPPER is preserved untouched AND CARGO_PROFILE_*_INCREMENTAL
                # is unified to false so Cargo does not defeat cache sharing.
                for wrapper in ("/custom/sccache", "sccache", "/opt/kache/kache"):
                    with self.subTest(wrapper=wrapper):
                        got_cache = self._run_helper({**base, "RUSTC_WRAPPER": wrapper})
                        self.assertEqual(got_cache["W"], wrapper)
                        self.assertEqual(got_cache["I"], "0")
                        self.assertEqual(got_cache["DI"], "false")
                        self.assertEqual(got_cache["RI"], "false")
                        self.assertEqual(got_cache["TI"], "false")
                        self.assertEqual(got_cache["BI"], "false")

                # Giant lock wrapping sccache/kache also disables incremental across profiles.
                got_giant = self._run_helper({
                    **base,
                    "RUSTC_WRAPPER": "/repo/scripts/ci/cargo-giant-lock.sh",
                    "CARGO_GROUPS_INNER_WRAPPER": "/usr/local/bin/sccache",
                })
                self.assertEqual(got_giant["W"], "/repo/scripts/ci/cargo-giant-lock.sh")
                self.assertEqual(got_giant["I"], "0")
                self.assertEqual(got_giant["RI"], "false")

                # Rule #0 Yield-If-Set with non-cache wrapper (e.g. rustc-parallel-acpmux.sh):
                # both RUSTC_WRAPPER and caller incremental settings stay untouched.
                got_yield = self._run_helper({**base, "RUSTC_WRAPPER": "/custom/rustc-parallel-acpmux.sh"})
                self.assertEqual(got_yield["W"], "/custom/rustc-parallel-acpmux.sh")
                self.assertEqual(got_yield["RI"], "true")
                self.assertEqual(got_yield["DI"], "true")

                # Explicit opt-out via CMUX_RUST_CACHE=off.
                got_off = self._run_helper({**base, "CMUX_RUST_CACHE": "off"})
                self.assertEqual(got_off["W"], "")
                self.assertEqual(got_off["RI"], "true")
                self.assertEqual(got_off["DI"], "true")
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
