#!/usr/bin/env python3
"""rust-workspaces.py run ends a hung test binary red after a silence, instead of waiting out the job's timeout.

cmux-next-ios/rust's services_over_webrtc and roaming.rs's blackout tests printed "has been running for over 60
seconds" and then nothing until the 45-minute job timeout cancelled them (jobs 141040688725, 141077610801,
141103478077, 141220251141; 2026-11-28/29)."""
from __future__ import annotations

import importlib.util
import io
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("rust_workspaces", ROOT / ".github/scripts/rust-workspaces.py")
rw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rw)


def fake_cargo(script: str) -> list[str]:
    return [sys.executable, "-c", script]


class TestStall(unittest.TestCase):
    def run_it(self, script: str, stall: str) -> tuple[int, str, float]:
        out = io.StringIO()
        start = time.monotonic()
        with tempfile.TemporaryDirectory() as cwd, mock.patch.object(sys, "stderr", out), \
                mock.patch("sys.stdout", out):
            rc, _ = rw.run_cargo(fake_cargo(script), Path(cwd), {"RUST_WORKSPACES_TEST_STALL_S": stall,
                                                                  "PATH": "/usr/bin:/bin"})
        return rc, out.getvalue(), time.monotonic() - start

    def test_a_silent_test_binary_ends_red_naming_the_hung_test(self) -> None:
        script = ("import time,sys\n"
                  "print('     Running tests/roaming.rs (target/debug/deps/roaming-1)', flush=True)\n"
                  "print('test fast ... ok', flush=True)\n"
                  "print('test wireguard_link_survives_a_30s_blackout has been running for over 60 seconds', flush=True)\n"
                  "print('test settles has been running for over 60 seconds', flush=True)\n"
                  "print('test settles ... ok', flush=True)\n"
                  "time.sleep(60)\n")
        rc, out, took = self.run_it(script, "1.5")
        self.assertEqual(rc, 124)
        self.assertLess(took, 20)
        self.assertIn("rust-workspaces test hang", out)
        self.assertIn("wireguard_link_survives_a_30s_blackout", out)
        self.assertNotIn("still running: wireguard_link_survives_a_30s_blackout, settles", out)

    def test_a_quiet_compile_before_any_test_binary_is_not_cut(self) -> None:
        script = ("import time\n"
                  "print('   Compiling big v0.1.0', flush=True)\n"
                  "time.sleep(2.5)\n"
                  "print('     Running tests/a.rs (target/debug/deps/a-1)', flush=True)\n"
                  "print('test a ... ok', flush=True)\n")
        rc, out, _ = self.run_it(script, "1")
        self.assertEqual(rc, 0)
        self.assertNotIn("test hang", out)

    def test_exit_code_passes_through(self) -> None:
        rc, _, _ = self.run_it("import sys; print('     Running x', flush=True); sys.exit(101)", "5")
        self.assertEqual(rc, 101)

    def test_stale_lock_refusals_are_still_collected(self) -> None:
        line = rw.STALE_LOCK_HINT
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as cwd, mock.patch.object(sys, "stderr", out):
            rc, refusals = rw.run_cargo(fake_cargo(f"import sys; sys.stderr.write({line!r} + '\\n'); sys.exit(101)"),
                                        Path(cwd), {"PATH": "/usr/bin:/bin"})
        self.assertEqual(rc, 101)
        self.assertEqual(len(refusals), 1)

    def test_default_deadline_is_well_past_the_slowest_green_binary(self) -> None:
        self.assertGreaterEqual(rw.test_stall_s({}), 600)
        self.assertEqual(rw.test_stall_s({"RUST_WORKSPACES_TEST_STALL_S": "bad"}), rw.TEST_STALL_S)


if __name__ == "__main__":
    unittest.main()
