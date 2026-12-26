#!/usr/bin/env python3
"""Parity and mock-safety tests for cmux-next-ios/scripts Wave 1."""
from __future__ import annotations

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent


def _load(name: str, mod_name: str):
    spec = importlib.util.spec_from_file_location(mod_name, HERE / name)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


scanners = _load("ios_source_scanners.py", "ios_source_scanners_w1")
review_gate = _load("app_review_gate.py", "app_review_gate_w1")
asc_pkg = _load("asc_review_package.py", "asc_review_package_w1")
asc_sign = _load("asc_ensure_signing.py", "asc_ensure_signing_w1")


def _start_keepalive_server():
    accepts = [0]

    class KeepAliveHandler(_hs.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_):
            pass

        def setup(self):
            accepts[0] += 1
            super().setup()

        def do_GET(self):
            if self.path == "/fail":
                body = json.dumps({"errors": [{"code": "NOT_FOUND"}]}).encode()
                self.send_response(404)
            else:
                body = json.dumps({"data": [{"path": self.path}]}).encode()
                self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            self.wfile.write(body)

    srv = _hs.ThreadingHTTPServer(("127.0.0.1", 0), KeepAliveHandler)
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv, accepts


class IosScriptsWave1Tests(unittest.TestCase):
    def test_ios_source_scanners_exact_parity(self) -> None:
        ios_root = ROOT / "cmux-next-ios"
        tests_dir = ios_root / "CmuxMobileKit" / "Tests" / "CmuxMobileModelTests"
        t1 = tests_dir / "NoRawTimeoutCopyTests.swift"
        t2 = tests_dir / "RemovedChiefStatesTests.swift"
        self.assertEqual(scanners.run_no_raw_timeout_copy(ios_root, t1), [])
        self.assertEqual(scanners.run_removed_chief_states(ios_root, t2), [])

        # Positive detection parity on a synthetic tree with banned literal & banned code
        with tempfile.TemporaryDirectory() as td:
            fake_ios = Path(td)
            src = fake_ios / "CmuxMobileKit" / "Sources"
            app = fake_ios / "App"
            src.mkdir(parents=True)
            app.mkdir(parents=True)
            for i in range(105):
                (src / f"Clean{i}.swift").write_text(f"let clean{i} = \"ok\"\n", encoding="utf-8")
            (src / "BadTimeout.swift").write_text('let msg = "The Mac didn\'t answer."\n', encoding="utf-8")
            (app / "BadChief.swift").write_text('let x = ChiefOffCardView()\n', encoding="utf-8")
            (src / "CmuxMobileShell").mkdir()
            (src / "CmuxMobileShell" / "RootView.swift").write_text("struct RootView {}\n", encoding="utf-8")
            (src / "CmuxMobileShell" / "ShellModel.swift").write_text(
                "func messageChief(about subject: ChiefMessageAbout) {}\n", encoding="utf-8"
            )
            hits1 = scanners.run_no_raw_timeout_copy(fake_ios, t1)
            self.assertEqual(len(hits1), 1)
            self.assertIn("BadTimeout.swift:1:", hits1[0])
            hits2 = scanners.run_removed_chief_states(fake_ios, t2)
            self.assertTrue(any("BadChief.swift:1:" in h for h in hits2))

    def test_app_review_gate_scandir_and_caches(self) -> None:
        lint = review_gate.Lint(ROOT, "appstore")
        files = list(lint.swift_files())
        self.assertGreater(len(files), 50)
        j1 = lint._joined_texts()
        j2 = lint._joined_texts()
        self.assertIs(j1, j2)
        m1 = lint.metadata(report=True)
        m2 = lint.metadata(report=False)
        self.assertIs(m1, m2)

    def test_asc_clients_keepalive_reuse_and_mock_safety(self) -> None:
        srv, accepts = _start_keepalive_server()
        base = f"http://127.0.0.1:{srv.server_address[1]}"
        old_base = os.environ.get("CMUX_ASC_API_BASE_URL")
        old_tok = os.environ.get("CMUX_ASC_TEST_TOKEN")
        os.environ["CMUX_ASC_API_BASE_URL"] = base
        os.environ["CMUX_ASC_TEST_TOKEN"] = "test-tok"
        try:
            api1 = asc_pkg.Api()
            for i in range(10):
                res = api1.get(f"/v1/p/{i}")
                self.assertEqual(res["data"][0]["path"], f"/v1/p/{i}")
            self.assertEqual(accepts[0], 1)
            with self.assertRaises(asc_pkg.PackageError):
                api1.get("/fail")
            api1.close()

            before = accepts[0]
            api2 = asc_sign.Api()
            for i in range(10):
                res = api2.request("GET", f"/v1/s/{i}")
                self.assertEqual(res["data"][0]["path"], f"/v1/s/{i}")
            self.assertEqual(accepts[0] - before, 1)
            with self.assertRaises(asc_sign.EnsureError):
                api2.request("GET", "/fail")
            api2.close()

            # Mock safety: patching urllib.request.urlopen bypasses keep-alive
            class FakeResp:
                def __enter__(self):
                    return self

                def __exit__(self, *_):
                    return False

                def read(self):
                    return b'{"mocked": true}'

            with mock.patch.object(asc_pkg.urllib.request, "urlopen", return_value=FakeResp()) as m_open:
                self.assertEqual(asc_pkg.Api().get("/v1/m"), {"mocked": True})
                m_open.assert_called_once()
        finally:
            srv.shutdown()
            srv.server_close()
            if old_base is None:
                os.environ.pop("CMUX_ASC_API_BASE_URL", None)
            else:
                os.environ["CMUX_ASC_API_BASE_URL"] = old_base
            if old_tok is None:
                os.environ.pop("CMUX_ASC_TEST_TOKEN", None)
            else:
                os.environ["CMUX_ASC_TEST_TOKEN"] = old_tok


if __name__ == "__main__":
    unittest.main()
