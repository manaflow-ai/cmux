#!/usr/bin/env python3
"""Parity and mock-safety tests for scripts/measure/ Wave 5 finale optimizations."""
from __future__ import annotations

import http.server
import importlib.util
import json
import os
from pathlib import Path
import socketserver
import sys
import tempfile
import threading
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]


def _load(name: str, rel: str):
    path = ROOT / rel
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _write_proc_entry(proc: Path, pid: int, comm: str, ppid: int, utime: int, stime: int, rss_pages: int, cmdline: bytes) -> None:
    d = proc / str(pid)
    d.mkdir(parents=True, exist_ok=True)
    fields = [
        "S", str(ppid), "1", "1", "0", "-1", "0",
        "0", "0", "0", "0",
        str(utime), str(stime), "0", "0",
        "20", "0", "1", "0", "100", "4096", str(rss_pages),
    ]
    (d / "stat").write_bytes(f"{pid} ({comm}) {' '.join(fields)}\n".encode("ascii"))
    (d / "comm").write_bytes((comm + "\n").encode("ascii"))
    (d / "statm").write_bytes(f"1000 {rss_pages} 10 1 0 100 0\n".encode("ascii"))
    (d / "cmdline").write_bytes(cmdline)


class MeasureWave5PerfTests(unittest.TestCase):
    def test_rust_dev_loop_tree_usage_and_blaze_rss(self):
        mod = _load("test_w5_rdl", "scripts/measure/rust-dev-loop.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "a").mkdir()
            (root / "a" / "f1.bin").write_bytes(b"abcd" * 100)
            os.symlink(root / "a" / "f1.bin", root / "a" / "link.bin")
            usage = mod.tree_usage(root)
            self.assertEqual(usage["logical_bytes"], 400)
            self.assertGreater(usage["allocated_bytes"], 0)

            proc = root / "proc"
            proc.mkdir()
            _write_proc_entry(proc, 100, "blaze-daemon", 1, 0, 0, 512, b"blaze-daemon\x00")
            _write_proc_entry(proc, 101, "python3", 1, 0, 0, 2048, b"python3\x00")
            self.assertEqual(mod._proc_blaze_rss_mb(str(proc)), round((512 * mod._PAGE_KIB) / 1024, 1))

        fake = mock.Mock(stdout=" 2048 blaze\n 4096 python3\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(mod.blaze_rss_mb(), 2.0)
            mrun.assert_called_once()

    def test_ios_live_duress_proc_and_mocks(self):
        mod = _load("test_w5_ild", "scripts/measure/ios-live-duress.py")
        udid = "11111111-2222-3333-4444-555555555555"
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            proc.mkdir()
            app_cmd = f"/sims/{udid}/CmuxMobileApp.app/CmuxMobileApp".encode()
            sim_cmd = f"launchd_sim\x00/sims/{udid}/data".encode()
            _write_proc_entry(proc, 200, "CmuxMobileApp", 1, 150, 50, 1024, app_cmd)
            _write_proc_entry(proc, 201, "launchd_sim", 1, 300, 100, 2048, sim_cmd)
            self.assertEqual(mod._proc_app_pid(udid, str(proc)), 200)
            app_mb, sim_mb = mod._proc_memory_mb(udid, str(proc))
            self.assertAlmostEqual(app_mb, (1024 * mod._PAGE_KIB) / 1024.0)
            self.assertAlmostEqual(sim_mb, (3072 * mod._PAGE_KIB) / 1024.0)
            app_cpu, sim_cpu = mod._proc_cpu_used(udid, str(proc))
            self.assertEqual(app_cpu, {200: 200.0 / mod._CLK_TCK})
            self.assertEqual(sim_cpu, {200: 200.0 / mod._CLK_TCK, 201: 400.0 / mod._CLK_TCK})

    def test_launch_capture_probe_proc_and_mocks(self):
        mod = _load("test_w5_lcp", "scripts/measure/launch-capture-probe.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            proc.mkdir()
            _write_proc_entry(proc, 300, "cmux", 42, 0, 0, 10, b"/opt/App/cmux\x00--flag\x00")
            _write_proc_entry(proc, 301, "cmux", 42, 0, 0, 10, b"/opt/App/cmux-other\x00")
            self.assertEqual(mod._proc_ppid_of(300, str(proc)), "42")
            self.assertEqual(mod._proc_pids_of("/opt/App/cmux", str(proc)), [300])

        fake = mock.Mock(stdout=" 300 /opt/App/cmux --flag\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(mod.pids_of("/opt/App/cmux"), [300])
            mrun.assert_called_once()

    def test_crash_notice_nightly_pgrep_exact(self):
        mod = _load("test_w5_cnn", "scripts/measure/crash-notice-nightly.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            proc.mkdir()
            _write_proc_entry(proc, 400, "cmux", 1, 0, 0, 10, b"/tmp/t/App.app/Contents/MacOS/cmux\x00")
            _write_proc_entry(proc, 401, "cmux", 1, 0, 0, 10, b"/tmp/t/App.app/Contents/MacOS/cmux\x00--extra\x00")
            self.assertEqual(mod._proc_pgrep_exact_full("/tmp/t/App.app/Contents/MacOS/cmux", str(proc)), ["400"])

        fake = mock.Mock(stdout="400\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(mod._pgrep_exact_full("/tmp/t/cmux"), ["400"])
            mrun.assert_called_once()

    def test_ios_rotate_attachments_and_runs(self):
        mod = _load("test_w5_ir", "scripts/measure/ios_rotate.py")
        with tempfile.TemporaryDirectory() as td:
            ev = Path(td)
            d1 = ev / "a" / "ui-duress-heavy-attachments"
            d1.mkdir(parents=True)
            f1 = d1 / "rot-trace-chat_0_12345678-1234-1234-1234-1234567890ab.txt"
            f1.write_text("ok")
            f2 = d1 / "exported.txt"
            f2.write_text("ok2")
            (d1 / "manifest.json").write_text(json.dumps([{"attachments": [
                {"suggestedHumanReadableName": "rot-trace-term.txt", "exportedFileName": "exported.txt"}
            ]}]))
            att = mod.attachments(ev, "trace")
            self.assertEqual(att, {"chat": f1, "term": f2})
            self.assertEqual(mod.runs(ev), [("heavy", d1)])

    def test_local_summary_gate_mlx_and_http_keepalive(self):
        mod = _load("test_w5_lsg", "scripts/measure/local_summary_gate.py")
        with tempfile.TemporaryDirectory() as td:
            hf = Path(td)
            m1 = hf / "hub" / "models--mlx-community--small"
            m2 = hf / "hub" / "models--mlx-community--big"
            m1.mkdir(parents=True)
            m2.mkdir(parents=True)
            (m1 / "w.bin").write_bytes(b"a" * 10)
            (m2 / "w.bin").write_bytes(b"a" * 100)
            with mock.patch.dict(os.environ, {"HF_HOME": str(hf)}):
                self.assertEqual(mod.mlx_models(), [m1, m2])

        class _H(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, *args):
                pass
            def address_string(self):
                return self.client_address[0]
            def do_POST(self):
                n = int(self.headers.get("Content-Length", "0"))
                if n:
                    self.rfile.read(n)
                out = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

        class _S(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True
            allow_reuse_address = True

        srv = _S(("127.0.0.1", 0), _H)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            url = f"http://127.0.0.1:{port}/test"
            self.assertEqual(json.load(mod._http(url, {"a": 1}, timeout=5)), {"ok": True})
            self.assertEqual(json.load(mod._http(url, {"a": 2}, timeout=5)), {"ok": True})
        finally:
            mod._close_http_conns()
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    unittest.main()
