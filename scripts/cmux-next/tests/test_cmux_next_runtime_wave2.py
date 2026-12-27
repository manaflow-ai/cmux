#!/usr/bin/env python3
"""Parity and mock-safety tests for scripts/cmux-next/ Wave 2 (perf-cron batching & keep-alive)."""
from __future__ import annotations

import http.server
import importlib.util
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
_gfe_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests" / "git_fixture_env.py")
_gfe = importlib.util.module_from_spec(_gfe_spec)
_gfe_spec.loader.exec_module(_gfe)


def _load(name: str, rel: str):
    path = ROOT / rel
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _make_git_repo(root: Path, files: dict[str, str]) -> str:
    env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t")
    subprocess.run(["git", "init", "-q", str(root)], check=True, env=env, timeout=30)
    for rel, text in files.items():
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
    subprocess.run(["git", "-C", str(root), "add", "."], check=True, env=env, timeout=30)
    subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "init"], check=True, env=env, timeout=30)
    return subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True, timeout=30).strip()


class PerfCronWave2Tests(unittest.TestCase):
    def test_perf_cron_batch_matches_non_batch_supported_parts(self):
        pc = _load("test_w2_pc", "scripts/cmux-next/perf-cron.py")
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            sha = _make_git_repo(repo, {
                "scripts/cmux-next/perf-stress-session.py": "# ok\n",
                "scripts/cmux-next/split-spring-terminal.py": "--suite=launch --suite=typing-frame\n",
                "scripts/cmux-next/typing-frame-bench.py": '"key_to_frame_values" --modes agentpane\n',
                "scripts/cmux-next/bench-startup.py": '"--activation" "--fresh-copy" "--ready-mark" SEED_CHAT_ACTION\n',
                "scripts/cmux-next/load_modes.py": "# ok\n",
                "scripts/cmux-next/perf-budgets.py": '"surfaces_scale": {}\n',
                "scripts/cmux-next/idle-budget.py": "def cron_report(): pass\n",
            })
            orig_root = pc.ROOT
            pc.ROOT = str(repo)
            try:
                batched = pc.supported_parts_at(sha)
                orig_has = pc.has_path
                with mock.patch.object(pc, "has_path", side_effect=orig_has):
                    unbatched = pc.supported_parts_at(sha)
                self.assertEqual(batched, unbatched)
                self.assertIn("launch-cold", batched)
                self.assertIn("typing-load", batched)
            finally:
                pc.ROOT = orig_root

    def test_perf_cron_http_json_keepalive_and_mock_fallback(self):
        pc = _load("test_w2_pc_http", "scripts/cmux-next/perf-cron.py")

        class _H(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, *args):
                pass
            def address_string(self):
                return self.client_address[0]
            def do_GET(self):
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
            url = f"http://127.0.0.1:{port}/s"
            self.assertEqual(pc.http_json(url, timeout=5), {"ok": True})
            self.assertEqual(pc.http_json(url, timeout=5), {"ok": True})
        finally:
            pc._close_http_json_conns()
            srv.shutdown()
            srv.server_close()

        class _FakeResp:
            def __enter__(self):
                return self
            def __exit__(self, *a):
                pass
            def read(self):
                return b'{"mocked":1}'

        with mock.patch.object(pc.urllib.request, "urlopen", return_value=_FakeResp()) as mopen:
            self.assertEqual(pc.http_json("http://127.0.0.1:9/x", timeout=5), {"mocked": 1})
            mopen.assert_called_once()

    def test_arch_report_batch_exceptions_and_export(self):
        ar = _load("test_w2_ar", "scripts/cmux-next/perf-cron-arch-report.py")
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / "repo"
            sha = _make_git_repo(repo, {
                "plans/cmux-next/arch-exceptions/a.json": '{"id":"a"}\n',
                "plans/cmux-next/arch-exceptions/b.json": '{"id":"b"}\n',
                "plans/cmux-next/arch-exceptions/bad.json": "{not json\n",
                ar.COUNTS_SCRIPT: "# counts\n",
                ar.COUNTS_HELPER: "# helper\n",
            })
            dl = ar.Deadline(30)
            fast_ex = ar.exception_files_at(dl, str(repo), sha)
            orig_fa = ar.file_at
            with mock.patch.object(ar, "file_at", side_effect=orig_fa):
                slow_ex = ar.exception_files_at(dl, str(repo), sha)
            self.assertEqual(fast_ex, [{"id": "a"}, {"id": "b"}])
            self.assertEqual(fast_ex, slow_ex)

            oid_s = subprocess.check_output(["git", "-C", str(repo), "rev-parse", f"{sha}:{ar.COUNTS_SCRIPT}"], text=True, timeout=30).strip()
            oid_h = subprocess.check_output(["git", "-C", str(repo), "rev-parse", f"{sha}:{ar.COUNTS_HELPER}"], text=True, timeout=30).strip()
            dest = Path(td) / "out"
            ar.export_counts_script(dl, str(repo), [(oid_s, ar.COUNTS_SCRIPT), (oid_h, ar.COUNTS_HELPER)], str(dest))
            self.assertEqual((dest / ar.COUNTS_SCRIPT).read_text(), "# counts\n")
            self.assertEqual((dest / ar.COUNTS_HELPER).read_text(), "# helper\n")


if __name__ == "__main__":
    unittest.main()
