#!/usr/bin/env python3
"""Parity and mock-safety tests for cmux-next-ios/verify/e2e/ Wave 1 optimizations."""
from __future__ import annotations

import ast
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

E2E_DIR = Path(__file__).resolve().parent
if str(E2E_DIR) not in sys.path:
    sys.path.insert(0, str(E2E_DIR))

import e2e  # noqa: E402
import journey  # noqa: E402
import mac  # noqa: E402
import rig_cleanup  # noqa: E402
import transport_verify  # noqa: E402


def _extract_roam_helpers() -> dict:
    src = (E2E_DIR / "roam_probe.py").read_text(encoding="utf-8")
    tree = ast.parse(src, filename=str(E2E_DIR / "roam_probe.py"))
    ns: dict = {"os": os, "shutil": __import__("shutil"), "subprocess": subprocess, "sys": sys}
    wanted = {"_ORIG_SUBPROCESS_RUN", "_subprocess_run_is_real", "_pid_alive", "_pgrep_busy"}
    for node in tree.body:
        if isinstance(node, ast.Assign):
            targets = [t.id for t in node.targets if isinstance(t, ast.Name)]
            if any(t in wanted for t in targets):
                mod = ast.Module(body=[node], type_ignores=[])
                exec(compile(mod, "roam_probe.py", "exec"), ns)
        elif isinstance(node, ast.FunctionDef) and node.name in wanted:
            mod = ast.Module(body=[node], type_ignores=[])
            exec(compile(mod, "roam_probe.py", "exec"), ns)
    return ns


class IosVerifyE2EWave1Tests(unittest.TestCase):
    def test_rig_cleanup_process_start_and_group_alive_parity(self):
        pid = os.getpid()
        start = rig_cleanup.process_start(pid)
        self.assertIsInstance(start, int)
        self.assertGreater(start, 1_500_000_000)
        self.assertTrue(rig_cleanup.same_process(pid, start))
        self.assertTrue(rig_cleanup.group_alive(os.getpgrp()))
        # Mock-safety: patching subprocess.run bypasses /proc fast paths.
        fake = subprocess.CompletedProcess(["ps"], 1, stdout="", stderr="err")
        with mock.patch.object(rig_cleanup.os, "killpg"), \
                mock.patch.object(rig_cleanup.subprocess, "run", return_value=fake):
            self.assertTrue(rig_cleanup.group_alive(4242))

    def test_mac_device_id_and_link_events_parity(self):
        with tempfile.TemporaryDirectory() as tmp:
            m = mac.Mac(os.path.join(tmp, "rig"), os.path.join(tmp, "App.app"))
            m._bundle = "com.cmuxterm.app.debug.test"
            state = os.path.join(tmp, "state")
            os.makedirs(os.path.join(state, "nested"))
            with open(os.path.join(state, "nested", "large.bin"), "wb") as fh:
                fh.write(b"x" * 5000)
            with open(os.path.join(state, "nested", "meta.json"), "w") as fh:
                fh.write('{"deviceId": "dev-abc-123"}\n')
            with open(os.path.join(state, "cmux-mobile-host.log"), "w") as fh:
                fh.write(
                    "2026-12-25T10:00:00.123456Z INFO unrelated line\n"
                    "2026-12-25T10:00:01.250000Z INFO cmux_mobile_host::host: link up\n"
                    "2026-12-25T10:00:05.500000Z INFO cmux_mobile_host::host: link down\n"
                )
            with mock.patch.object(mac.Mac, "hostd_state", new_callable=mock.PropertyMock, return_value=state):
                self.assertEqual(m.device_id(), "dev-abc-123")
                ev = m.link_events(1798192801.0)
            self.assertEqual(len(ev), 2)
            self.assertEqual([e[1] for e in ev], ["up", "down"])
            self.assertAlmostEqual(ev[0][0], 1798192801.25, places=5)
            self.assertAlmostEqual(ev[1][0], 1798192805.5, places=5)

    def test_mac_main_pids_mock_safety(self):
        m = mac.Mac("/tmp/rig", "/tmp/Demo.app")
        fake = subprocess.CompletedProcess(["pgrep"], 0, stdout="101\n202\n", stderr="")
        with mock.patch.object(mac.subprocess, "run", return_value=fake):
            self.assertEqual(m.main_pids(), [101, 202])
            self.assertEqual(m.hostd_pids(), [101, 202])

    def test_e2e_newest_mac_app_and_batched_xcframework_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            builds = Path(tmp) / "cmux-mobile-builds"
            a1 = builds / "20261224-e2e/app/cmux DEV one.app"
            a2 = builds / "20261225-e2e/app/cmux DEV two.app"
            a1.mkdir(parents=True)
            a2.mkdir(parents=True)
            os.utime(a1, (1000, 1000))
            os.utime(a2, (2000, 2000))
            with mock.patch.dict(os.environ, {"HOME": tmp}):
                self.assertEqual(e2e.newest_mac_app(), str(a2))

            # Verify batched rev-parse produces identical key and only forks git once.
            calls = []
            def fake_sh(*args, **kwargs):
                calls.append(args)
                return subprocess.CompletedProcess(args, 0, stdout="aaa\nbbb\nccc\n", stderr="")

            fake_cnx = Path(tmp) / "repo/cmux-next-ios"
            dest = fake_cnx / "CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework"
            dest.mkdir(parents=True)
            expected_key = __import__("hashlib").sha1(b"aaa\nbbb\nccc\n").hexdigest()[:16]
            (Path(str(dest) + ".key")).write_text(expected_key)
            with mock.patch.object(e2e, "CNX", str(fake_cnx)), mock.patch.object(e2e, "sh", side_effect=fake_sh):
                e2e.ensure_xcframework(lambda _msg: None)
            self.assertEqual(len(calls), 1)

    def test_journey_app_pid_mock_safety(self):
        j = journey.Journey(types.SimpleNamespace(udid="TEST-UDID"), None, "/tmp", "/tmp/a.app", lambda _m: None)
        fake = subprocess.CompletedProcess(["pgrep"], 0, stdout="777\n888\n", stderr="")
        with mock.patch.object(journey.subprocess, "run", return_value=fake):
            self.assertEqual(j.app_pid(), 777)

    def test_transport_verify_hostd_lines_and_capture_dirs(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state"
            state.mkdir()
            (state / "cmux-mobile-host.log").write_text(
                "2026-12-25T10:00:00.100000Z INFO noise\n"
                "2026-12-25T10:00:02.500000Z INFO link up phone=\"iPhone\"\n"
                "2026-12-25T10:00:04.000000Z INFO relay_retired ok\n",
                encoding="utf-8",
            )
            r = object.__new__(transport_verify.TV)
            r.mac = types.SimpleNamespace(hostd_state=str(state))
            lines = r.hostd_lines(1798192801.0, r"link up|relay_retired")
            self.assertEqual(len(lines), 2)
            self.assertIn("link up", lines[0])
            self.assertIn("relay_retired", lines[1])

            cap_root = Path(tmp) / "caps"
            (cap_root / "a/b").mkdir(parents=True)
            (cap_root / "a/b/capture.json").write_text("{}")
            (cap_root / "a/b/screen.mp4").write_bytes(b"mp4")
            (cap_root / "c").mkdir()
            (cap_root / "c/capture.json").write_text("{}")
            self.assertEqual(r._capture_dirs(str(cap_root)), [str(cap_root / "a/b")])

            # _proc_env_text reads current process env on Linux without forking ps.
            env_txt = transport_verify._proc_env_text(os.getpid())
            self.assertIsInstance(env_txt, str)
            if sys.platform == "linux":
                self.assertIn("PATH=", env_txt)

    def test_roam_probe_helpers(self):
        ns = _extract_roam_helpers()
        self.assertTrue(ns["_pid_alive"](os.getpid()))
        self.assertIsInstance(ns["_pgrep_busy"]("definitely-not-a-real-process-marker-xyz"), bool)


if __name__ == "__main__":
    unittest.main()
