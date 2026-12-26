"""Parity and mock-safety tests for cmux-next-ios/verify Wave 3B Finale."""
from __future__ import annotations

import binascii
import importlib.util
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

VERIFY_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
E2E_DIR = os.path.join(VERIFY_DIR, "e2e")
if VERIFY_DIR not in sys.path:
    sys.path.insert(0, VERIFY_DIR)
if E2E_DIR not in sys.path:
    sys.path.insert(0, E2E_DIR)


def _load(rel_path, mod_name):
    p = os.path.join(VERIFY_DIR, rel_path)
    spec = importlib.util.spec_from_file_location(mod_name, p)
    m = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = m
    spec.loader.exec_module(m)
    return m


link_soak = _load("e2e/link_soak.py", "link_soak_w3b")
chief_qa_live = _load("chief_qa_live.py", "chief_qa_live_w3b")
home_parity_live = _load("multimac/home_parity_live.py", "home_parity_live_w3b")
rows_run = _load("push-matrix/rows_run.py", "rows_run_w3b")
pushrig = _load("push-matrix/pushrig.py", "pushrig_w3b")
pushphone = _load("push-matrix/pushphone.py", "pushphone_w3b")
termprobe = _load("termqa/termprobe.py", "termprobe_w3b")


def _start_unix_server(sock_path, handler):
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    srv.listen(16)
    srv.settimeout(0.1)
    stop = threading.Event()

    def loop():
        while not stop.is_set():
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                handler(conn)
            finally:
                try:
                    conn.close()
                except OSError:
                    pass

    t = threading.Thread(target=loop, daemon=True)
    t.start()

    def close():
        stop.set()
        try:
            srv.close()
        except OSError:
            pass
        t.join(timeout=2.0)

    return close


class Wave3BFinaleTests(unittest.TestCase):
    def test_link_soak_epoch_parse_and_summarize(self):
        self.assertAlmostEqual(link_soak.epoch_of("2026-12-25T10:20:30.123456"), 1798194030.123456, places=6)
        self.assertAlmostEqual(link_soak.epoch_of("2026-12-25T10:20:30.5"), 1798194030.5, places=6)
        log = "\n".join([
            "2026-12-25T10:00:00.000Z INFO noise: ignored line without keywords",
            '2026-12-25T10:00:01.000Z INFO host: link up session_id="a1b2c3d4-99" path=direct link_ready=42.5ms phone=dev1',
            '2026-12-25T10:00:05.000Z INFO host: link path changed session_id="a1b2c3d4-99" path=relay',
            '2026-12-25T10:00:10.000Z INFO host: link down session_id="a1b2c3d4-99" reason="idle timeout"',
            '2026-12-25T10:00:12.500Z INFO host: link up session_id="e5f60708-11" path=direct link_ready=18.0ms phone=dev1',
            '2026-12-25T10:00:13.000Z INFO host: media session up path=direct link_session="e5f60708-11"',
            '2026-12-25T10:00:14.000Z INFO host: media session failed error=ice failed timings=foo link_session="e5f60708-11"',
            '2026-12-25T10:00:15.000Z INFO host: media session down reason="closed"',
            '2026-12-25T10:00:16.000Z INFO host: signaling ended reason="eof"',
            "2026-12-25T10:00:17.000Z INFO host: signaling connected",
        ])
        since = link_soak.epoch_of("2026-12-25T10:00:00.500")
        evs = link_soak.parse_host(log, since, phone="dev1")
        self.assertEqual([e["ev"] for e in evs], [
            "up", "path", "down", "up", "media_up", "media_failed", "media_down", "signaling_down", "signaling_up",
        ])
        s = link_soak.summarize(evs)
        self.assertEqual(s["link_ups"], 2)
        self.assertEqual(s["link_downs"], 1)
        self.assertEqual(s["reconnect_s"], [2.5])
        self.assertEqual(s["lifetimes_s"][0], 9.0)
        self.assertEqual(s["paths"], {"direct": 2, "relay": 1})
        self.assertEqual(s["signaling_resets"], 1)

    def test_pushrig_tail_lines(self):
        with tempfile.TemporaryDirectory() as td:
            p = os.path.join(td, "host.log")
            lines = [f"line-{i:05d} payload-data-for-tail-test\n" for i in range(2500)]
            with open(p, "w") as f:
                f.writelines(lines)
            self.assertEqual(pushrig._tail_lines(p, 40), "".join(lines[-40:]))
            self.assertEqual(pushrig._tail_lines(p, 5), "".join(lines[-5:]))
            self.assertEqual(pushrig._tail_lines(p, 0), "")
            self.assertEqual(pushrig._tail_lines(os.path.join(td, "missing.log"), 10), "")

    def test_termprobe_crc_and_echo(self):
        with tempfile.TemporaryDirectory() as td:
            p = os.path.join(td, "term.txt")
            lines = []
            for i in (1, 2, 4, 4, 3):
                body = f"#{i:07d} hello-row-{i}"
                c = "%08x" % (binascii.crc32(body.encode()) & 0xFFFFFFFF)
                if i == 3:
                    c = "00000000"
                lines.append(f"{body} crc={c}\n")
            lines.append("noise line without markers\n")
            lines.append("TOTAL 5 deadbeef\n")
            with open(p, "w") as f:
                f.writelines(lines)
            res = termprobe.crc(p)
            self.assertEqual(res["rows"], 5)
            self.assertEqual(res["first"], 1)
            self.assertEqual(res["last"], 3)
            self.assertEqual(res["duplicated"], 1)
            self.assertFalse(res["in_order"])
            self.assertEqual(res["lost"], 0)
            self.assertEqual(res["crc_bad"], 1)
            self.assertEqual(res["crc_bad_ids"], [3])
            self.assertEqual(res["total"], (5, "deadbeef"))

    def test_rows_run_newest_session_calls_once_and_latest_json(self):
        calls = [0]

        def fake_sessions():
            calls[0] += 1
            return {"sessions": [{"sessionId": "old"}, {"sessionId": "new-1"}]}

        with mock.patch.object(rows_run, "sessions", side_effect=fake_sessions):
            self.assertEqual(rows_run.newest_session({"old"}), "new-1")
            self.assertEqual(calls[0], 1)

        with tempfile.TemporaryDirectory() as td:
            for name in ("01.json", "02.json", "ignore.txt"):
                with open(os.path.join(td, name), "w") as f:
                    f.write("{}")
            self.assertEqual(rows_run._latest_json_in(td), os.path.join(td, "02.json"))

    def test_home_parity_local_socket_and_mock_safety(self):
        uniq = f"w3b-{os.getpid()}"
        dbg_sock = f"/tmp/cmux-debug-cmux-mobile-e2e-{uniq}.sock"
        uid_dir = f"/tmp/cmux-tui-{os.getuid()}"
        os.makedirs(uid_dir, exist_ok=True)
        sess = f"chief-{uniq}"
        inbox_sock = os.path.join(uid_dir, f"{sess}.sock")
        for s in (dbg_sock, inbox_sock):
            try:
                os.unlink(s)
            except OSError:
                pass

        def dbg_handler(conn):
            with conn.makefile("rw") as f:
                req = json.loads(f.readline())
                if req["method"] == "debug.home":
                    res = {"chief_owner": {"session": sess}}
                else:
                    res = {"ok": req["method"]}
                f.write(json.dumps({"id": req["id"], "result": res}) + "\n")
                f.flush()

        def inbox_handler(conn):
            with conn.makefile("rw") as f:
                _ = f.readline()
                f.write(json.dumps({"id": "h", "data": {"rows": [{"title": "RowA"}]}}) + "\n")
                f.flush()

        c1 = _start_unix_server(dbg_sock, dbg_handler)
        c2 = _start_unix_server(inbox_sock, inbox_handler)
        try:
            rig = home_parity_live.MacRig("local")
            with mock.patch.object(home_parity_live.glob, "glob", return_value=[dbg_sock]):
                self.assertEqual(rig.debug("debug.home"), {"chief_owner": {"session": sess}})
                self.assertEqual(rig.home_inbox(), [{"title": "RowA"}])
            # Mock safety: patching rig.ssh bypasses local socket shortcut
            fake_r = subprocess.CompletedProcess([], 0, stdout='{"result":{"mock":true}}', stderr="")
            with mock.patch.object(rig, "ssh", return_value=fake_r) as m_ssh:
                self.assertEqual(rig.debug("debug.home"), {"mock": True})
                m_ssh.assert_called_once()
        finally:
            c1()
            c2()
            for s in (dbg_sock, inbox_sock):
                try:
                    os.unlink(s)
                except OSError:
                    pass

    def test_linux_proc_helpers_chief_and_pushphone(self):
        if sys.platform != "linux":
            return
        with tempfile.TemporaryDirectory() as td:
            bin_dir = os.path.join(td, "bin")
            os.makedirs(bin_dir, exist_ok=True)
            exe_name = f"FakeMobileApp{os.getpid()}"
            fake_exe = os.path.join(bin_dir, exe_name)
            os.symlink(sys.executable, fake_exe)
            udid = f"UDID-W3B-{os.getpid()}"
            app_marker = f"{udid}/data/Containers/Bundle/Application/ABC/CmuxMobileApp.app/CmuxMobileApp"
            p = subprocess.Popen([
                fake_exe,
                "-c",
                "import time; time.sleep(30)",
                "--session",
                "cmux-chief-w3b",
                "--socket",
                "/tmp/chief-w3b.sock",
                "--marker",
                app_marker,
            ])
            try:
                time.sleep(0.15)
                rss = chief_qa_live.app_rss_mb(exe_name)
                self.assertIsNotNone(rss)
                self.assertGreater(rss, 0.0)
                self.assertEqual(chief_qa_live._find_chief_socket(bin_dir), "/tmp/chief-w3b.sock")
                self.assertIn(str(p.pid), pushphone._app_pids(udid).splitlines())
                # Mock safety
                fake_r = subprocess.CompletedProcess([], 0, stdout="99999\n", stderr="")
                with mock.patch.object(pushphone.subprocess, "run", return_value=fake_r) as m_run:
                    self.assertEqual(pushphone._app_pids(udid), "99999")
                    m_run.assert_called_once()
            finally:
                if p.poll() is None:
                    p.kill()
                    p.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
