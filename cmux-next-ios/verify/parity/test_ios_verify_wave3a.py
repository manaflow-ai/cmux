"""Parity and mock-safety tests for cmux-next-ios/verify/parity Wave 3A."""
from __future__ import annotations

import json
import os
import plistlib
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import p3
import pq
import pq_browser_events
import pq_chats
import pq_chatx
import pq_convhooks
import pq_crows
import pq_panes
import pq_rows
import pq_tabs
import pq_ws


def _start_unix_server(sock_path, handler):
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    srv.listen(16)
    srv.settimeout(0.2)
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


def _daemon_handler(conn):
    with conn.makefile("rw") as f:
        for line in f:
            msg = json.loads(line)
            if msg.get("cmd") == "set-client-info":
                f.write(json.dumps({"id": msg["id"], "ok": True}) + "\n")
                f.flush()
            elif msg.get("cmd") == "list-workspaces":
                f.write(json.dumps({
                    "id": msg["id"],
                    "ok": True,
                    "data": {"workspaces": [{"key": "ws-1", "title": "Alpha"}]},
                }) + "\n")
                f.flush()
                return
            elif msg.get("protocol") == "cmux.protocol/2":
                f.write(json.dumps({
                    "id": msg["id"],
                    "ok": True,
                    "operation": msg["operation"],
                    "result": {"items": [1, 2]},
                }) + "\n")
                f.flush()
                return


def _acpmux_handler(tag):
    def handle(conn):
        with conn.makefile("rw") as f:
            for line in f:
                msg = json.loads(line)
                if msg.get("id") == 1:
                    f.write(json.dumps({"jsonrpc": "2.0", "id": 1, "result": {"ok": True}}) + "\n")
                    f.flush()
                elif msg.get("id") == 2:
                    f.write(json.dumps({
                        "jsonrpc": "2.0",
                        "id": 2,
                        "result": {"tag": tag, "method": msg["method"], "params": msg["params"]},
                    }) + "\n")
                    f.flush()
                    return
    return handle


def _app_handler(conn):
    with conn.makefile("rw") as f:
        line = f.readline()
        msg = json.loads(line)
        f.write(json.dumps({"id": msg["id"], "result": {"echo": msg["method"], "params": msg["params"]}}) + "\n")
        f.flush()


def _chief_handler(conn):
    with conn.makefile("rw") as f:
        for line in f:
            msg = json.loads(line)
            if msg.get("cmd") == "conversation-list":
                f.write(json.dumps({
                    "id": msg["id"],
                    "data": {
                        "conversations": [
                            {"id": "other", "participants": [{"agent_class": "user"}]},
                            {"id": "chief-1", "participants": [{"agent_class": "mux"}]},
                        ]
                    },
                }) + "\n")
                f.flush()
            elif msg.get("cmd") == "conversation-snapshot":
                f.write(json.dumps({
                    "id": msg["id"],
                    "data": {
                        "messages": [
                            {
                                "id": "m1",
                                "author": "chief",
                                "seq": 7,
                                "reply_to": "m0",
                                "parts": [
                                    {"type": "text", "text": "hello"},
                                    {"type": "image", "text": "ignored"},
                                    {"type": "text", "text": "world"},
                                ],
                            }
                        ]
                    },
                }) + "\n")
                f.flush()
                return


class Wave3AParityTests(unittest.TestCase):
    def test_load_save_roundtrip_and_missing(self):
        with tempfile.TemporaryDirectory() as td:
            old_state = pq.STATE
            pq.STATE = os.path.join(td, "sub", "state.json")
            try:
                self.assertEqual(pq.load(), {})
                pq.save({"udid": "U-1", "ws_name": "alpha"})
                got = pq.load()
                self.assertEqual(got, {"udid": "U-1", "ws_name": "alpha"})
                got["udid"] = "mutated"
                self.assertEqual(pq.load()["udid"], "U-1")
            finally:
                pq.STATE = old_state

    def test_local_rig_tag_and_cache_invalidation(self):
        with tempfile.TemporaryDirectory() as td:
            plist_path = os.path.join(td, "rig", "mac", "Fake.app", "Contents", "Info.plist")
            os.makedirs(os.path.dirname(plist_path), exist_ok=True)
            with open(plist_path, "wb") as f:
                plistlib.dump({"LSEnvironment": {"CMUX_TAG": "tag-alpha"}}, f)
            old_rbase, old_host = pq.RBASE, pq.HOST
            pq.RBASE, pq.HOST = td, "local"
            try:
                self.assertEqual(pq.local_rig_tag(), "tag-alpha")
                t_mod = p3._tabs()
                self.assertEqual(t_mod.TAG, "tag-alpha")
                with open(plist_path, "wb") as f:
                    plistlib.dump({"LSEnvironment": {"CMUX_TAG": "tag-beta-updated"}}, f)
                self.assertEqual(pq.local_rig_tag(), "tag-beta-updated")
                # Mock safety: non-local host routes through pq.rsh
                pq.HOST = "remote-host"
                fake_r = subprocess.CompletedProcess([], 0, stdout="remote-tag\n", stderr="")
                with mock.patch.object(pq, "rsh", return_value=fake_r) as m_rsh:
                    self.assertEqual(p3._tabs().TAG, "remote-tag")
                    m_rsh.assert_called_once()
            finally:
                pq.RBASE, pq.HOST = old_rbase, old_host

    def test_daemon_rpc_and_mock_safety(self):
        with tempfile.TemporaryDirectory() as td:
            uid_dir = os.path.join(td, f"cmux-tui-{os.getuid()}")
            os.makedirs(uid_dir, exist_ok=True)
            tag = f"w3a-{os.getpid()}"
            sock = os.path.join(uid_dir, f"cmux-app-{tag}.sock")
            close_srv = _start_unix_server(sock, _daemon_handler)
            plist_path = os.path.join(td, "rig", "mac", "Fake.app", "Contents", "Info.plist")
            os.makedirs(os.path.dirname(plist_path), exist_ok=True)
            with open(plist_path, "wb") as f:
                plistlib.dump({"LSEnvironment": {"CMUX_TAG": tag}}, f)

            old_host, old_rbase, old_tag = pq.HOST, pq.RBASE, pq_tabs.TAG
            old_tmpdir = os.environ.get("TMPDIR")
            pq.HOST, pq.RBASE, pq_tabs.TAG = "local", td, tag
            os.environ["TMPDIR"] = td
            try:
                self.assertEqual(
                    pq_tabs.mac_raw({"cmd": "list-workspaces"}),
                    {"workspaces": [{"key": "ws-1", "title": "Alpha"}]},
                )
                v2_res = pq_rows.v2("workspace.list", {"k": "v"})
                self.assertEqual(v2_res["operation"], "workspace.list")
                self.assertEqual(v2_res["result"], {"items": [1, 2]})
                ws_res = pq_ws._socket({"cmd": "list-workspaces", "id": "p2ws"})
                self.assertEqual(ws_res["data"]["workspaces"][0]["title"], "Alpha")

                # Mock safety: patching pq.rsh / pq_ws.rsh bypasses local shortcut
                fake_r = subprocess.CompletedProcess(
                    [], 0, stdout=json.dumps({"id": 1, "ok": True, "data": {"mocked": True}}), stderr=""
                )
                with mock.patch.object(pq, "rsh", return_value=fake_r) as m_rsh:
                    self.assertEqual(pq_tabs.mac_raw({"cmd": "list-workspaces"}), {"mocked": True})
                    m_rsh.assert_called_once()
                fake_ws = subprocess.CompletedProcess(
                    [], 0, stdout=json.dumps({"id": "p2ws", "mocked": True}), stderr=""
                )
                with mock.patch.object(pq_ws, "rsh", return_value=fake_ws) as m_ws:
                    self.assertEqual(pq_ws._socket({"cmd": "list-workspaces", "id": "p2ws"}), {"id": "p2ws", "mocked": True})
                    m_ws.assert_called_once()
            finally:
                close_srv()
                pq.HOST, pq.RBASE, pq_tabs.TAG = old_host, old_rbase, old_tag
                if old_tmpdir is None:
                    os.environ.pop("TMPDIR", None)
                else:
                    os.environ["TMPDIR"] = old_tmpdir

    def test_acpmux_rpc_latest_glob_and_mock_safety(self):
        with tempfile.TemporaryDirectory() as td:
            old_sock = os.path.join(td, "a-old.sock")
            new_sock = os.path.join(td, "b-new.sock")
            c1 = _start_unix_server(old_sock, _acpmux_handler("old"))
            c2 = _start_unix_server(new_sock, _acpmux_handler("new"))
            now = time.time()
            os.utime(old_sock, (now - 10, now - 10))
            os.utime(new_sock, (now, now))

            old_host, old_glob = pq.HOST, pq_chats.ACPMUX_GLOB
            old_env = os.environ.get("PQ_ACPMUX_SOCK")
            pq.HOST = "local"
            pq_chats.ACPMUX_GLOB = os.path.join(td, "*.sock")
            os.environ["PQ_ACPMUX_SOCK"] = os.path.join(td, "*.sock")
            try:
                self.assertEqual(pq_chats.acpmux("m.chats", {"a": 1})["tag"], "new")
                self.assertEqual(pq_panes.acpmux("m.panes", {"b": 2})["tag"], "new")
                self.assertEqual(pq_rows.acpmux("m.rows", {"c": 3})["tag"], "new")
                fake_r = subprocess.CompletedProcess([], 0, stdout='{"via":"mock"}', stderr="")
                with mock.patch.object(pq, "rsh", return_value=fake_r) as m_rsh:
                    self.assertEqual(pq_chats.acpmux("m.chats"), {"via": "mock"})
                    m_rsh.assert_called_once()
            finally:
                c1()
                c2()
                pq.HOST, pq_chats.ACPMUX_GLOB = old_host, old_glob
                if old_env is None:
                    os.environ.pop("PQ_ACPMUX_SOCK", None)
                else:
                    os.environ["PQ_ACPMUX_SOCK"] = old_env

    def test_app_call_parity_and_mock_safety(self):
        tag = f"w3a-app-{os.getpid()}"
        sock = f"/tmp/cmux-debug-{tag}.sock"
        try:
            os.unlink(sock)
        except OSError:
            pass
        close_srv = _start_unix_server(sock, _app_handler)
        old_host = pq.HOST
        old_tag = os.environ.get("PQ_TAG")
        pq.HOST = "local"
        os.environ["PQ_TAG"] = tag
        try:
            res = pq_chatx.app_call("debug.ping", {"n": 42})
            self.assertEqual(res, {"echo": "debug.ping", "params": {"n": 42}})
            fake_r = subprocess.CompletedProcess([], 0, stdout='{"result":{"mock":true}}', stderr="")
            with mock.patch.object(pq, "rsh", return_value=fake_r) as m_rsh:
                self.assertEqual(pq_chatx.app_call("debug.ping", {}), {"mock": True})
                m_rsh.assert_called_once()
        finally:
            close_srv()
            try:
                os.unlink(sock)
            except OSError:
                pass
            pq.HOST = old_host
            if old_tag is None:
                os.environ.pop("PQ_TAG", None)
            else:
                os.environ["PQ_TAG"] = old_tag

    def test_linux_proc_helpers_and_stop_pidfiles(self):
        if sys.platform != "linux":
            return
        with tempfile.TemporaryDirectory() as td:
            mac_dir = os.path.join(td, "rig", "mac")
            os.makedirs(mac_dir, exist_ok=True)
            fake_bin = os.path.join(mac_dir, "cmux-fake-chief")
            os.symlink(sys.executable, fake_bin)
            chief_sock = os.path.join(td, "chief.sock")
            close_srv = _start_unix_server(chief_sock, _chief_handler)

            env = dict(os.environ, CMUX_MOBILE_AGENT_TAB_HOST="agent-host-w3a")
            proc = subprocess.Popen(
                [
                    fake_bin,
                    "-c",
                    "import time; time.sleep(30)",
                    "--session",
                    "cmux-chief-w3a",
                    "--socket",
                    chief_sock,
                    "--tag",
                    f"w3a-marker-{os.getpid()}",
                ],
                env=env,
            )
            vid_udid = f"W3A-UDID-{os.getpid()}"
            vid_proc = subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(30)", f"io {vid_udid} recordVideo"],
            )
            site_proc = subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(30)", "w3a-site-server-marker"],
            )
            keep_proc = subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(30)", "w3a-unrelated-marker"],
            )
            old_host, old_rbase = pq.HOST, pq.RBASE
            old_site = pq_browser_events.SITE
            pq.HOST, pq.RBASE = "local", td
            pq_browser_events.SITE = td
            try:
                time.sleep(0.15)
                c1 = pq_convhooks.chief_messages(limit=4)
                self.assertEqual(c1, [{"id": "m1", "author": "chief", "seq": 7, "reply_to": "m0", "text": "hello world"}])
                c2 = pq_crows.chief_messages(limit=4)
                self.assertEqual(c2, [{"author": "chief", "seq": 7, "text": "hello world"}])
                self.assertEqual(pq.local_agent_tab_host(f"w3a-marker-{os.getpid()}"), "agent-host-w3a")
                self.assertIn(str(proc.pid), pq.local_matching_pids(f"w3a-marker-{os.getpid()}"))

                pq._stop_record_video(vid_udid)
                vid_proc.wait(timeout=5)
                self.assertNotEqual(vid_proc.returncode, None)

                with open(os.path.join(td, "a.pid"), "w") as f:
                    f.write(str(site_proc.pid))
                with open(os.path.join(td, "b.pid"), "w") as f:
                    f.write(str(keep_proc.pid))
                pq.local_stop_pidfiles(td, [("a.pid", "w3a-site-server-marker"), ("b.pid", "other-server")])
                site_proc.wait(timeout=5)
                self.assertIsNone(keep_proc.poll())
                self.assertFalse(os.path.exists(os.path.join(td, "a.pid")))
                self.assertFalse(os.path.exists(os.path.join(td, "b.pid")))
            finally:
                close_srv()
                pq.HOST, pq.RBASE = old_host, old_rbase
                pq_browser_events.SITE = old_site
                for p in (proc, vid_proc, site_proc, keep_proc):
                    if p.poll() is None:
                        p.kill()
                        p.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
