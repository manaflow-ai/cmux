#!/usr/bin/env python3
"""Parity and mock-safety tests for manaflow-ai/cmux/scripts/ Wave 5 Finale."""
from __future__ import annotations

import ast
import http.server
import importlib.util
import os
from pathlib import Path
import re
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]


def _load(name: str, rel: str):
    path = ROOT / rel
    if str(path.parent) not in sys.path:
        sys.path.insert(0, str(path.parent))
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _load_restore_fuzz_helpers(path: Path):
    tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    wanted_fns = {"_subprocess_run_is_real", "_ps_is_system", "_proc_read_bytes", "ps_table", "proc_env"}
    ns = {
        "os": os,
        "re": re,
        "shutil": shutil,
        "subprocess": subprocess,
        "sys": sys,
        "ENV_KEYS": ("HOME", "TMPDIR", "PATH"),
        "STATE_KEYS": ("CMUX_TAG",),
    }
    for node in tree.body:
        if isinstance(node, ast.FunctionDef) and node.name in wanted_fns:
            exec(compile(ast.Module(body=[node], type_ignores=[]), str(path), "exec"), ns)
        elif isinstance(node, ast.Assign):
            for t in node.targets:
                if isinstance(t, ast.Name) and t.id == "_ORIG_SUBPROCESS_RUN":
                    exec(compile(ast.Module(body=[node], type_ignores=[]), str(path), "exec"), ns)
        elif isinstance(node, ast.ClassDef) and node.name == "App":
            env_methods = [m for m in node.body if isinstance(m, ast.FunctionDef) and m.name == "environment"]
            mini_cls = ast.ClassDef(name="App", bases=[], keywords=[], body=env_methods, decorator_list=[])
            ast.fix_missing_locations(mini_cls)
            exec(compile(ast.Module(body=[mini_cls], type_ignores=[]), str(path), "exec"), ns)
    return ns


class CmuxScriptsFinaleWave5Tests(unittest.TestCase):
    def test_whats_new_digest_batched_build_parity(self):
        dg = _load("test_w5_dg", "scripts/whats-new/digest.py")
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t")
            subprocess.run(["git", "init", "-q", str(repo)], check=True, env=env, timeout=30)
            hdir = repo / "release-notes" / "next" / "highlights"
            hdir.mkdir(parents=True)
            for i in range(6):
                (hdir / f"item-{i:02d}.md").write_text(
                    f"title: Feature {i}\ncategory: new\ndocs: https://cmux.com/docs/updates\n\nSummary sentence for feature {i}.\n",
                    encoding="utf-8",
                )
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=env, timeout=30)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True, env=env, timeout=30)
            head = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, timeout=30).strip()

            prev_cwd = os.getcwd()
            os.chdir(repo)
            try:
                fast = dg.build("1.0.0-nightly.1", "2026-12-25", head)
                orig_git = dg.git
                with mock.patch.object(dg, "git", side_effect=orig_git):
                    slow = dg.build("1.0.0-nightly.1", "2026-12-25", head)
                self.assertEqual(fast, slow)
                self.assertEqual(len(fast["entries"]), 6)
            finally:
                os.chdir(prev_cwd)

    def test_restore_fuzz_proc_helpers_and_mock_safety(self):
        ns = _load_restore_fuzz_helpers(ROOT / "scripts/fuzz/restore/restore_fuzz.py")
        if sys.platform == "linux":
            rows = ns["ps_table"]()
            self.assertTrue(any(pid == os.getpid() for pid, _, _ in rows))
            pe = ns["proc_env"](os.getpid())
            self.assertEqual(pe["pid"], os.getpid())
            self.assertIsInstance(pe["argv"], str)
        fake = subprocess.CompletedProcess(["ps"], 0, stdout="  100 1 /bin/demo\n", stderr="")
        with mock.patch.object(subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(ns["ps_table"](), [(100, 1, "/bin/demo")])
            mrun.assert_called_once()

    def test_stress_cli_app_pids_and_mock_safety(self):
        sc = _load("test_w5_sc", "scripts/stress-cli-socket-api.py")
        name = f"stress-w5-{os.getpid()}"
        diag = sc.Diagnostics(Path("/tmp"), "demo", "/tmp/s.sock", name)
        if sys.platform == "linux":
            # The runner is shared: a neighbour may run something named "cmux DEV", so an empty list proves nothing.
            # A process of the test's own under this name must be found, and the test itself never.
            with subprocess.Popen(["sh", "-c", "read _", name], stdin=subprocess.PIPE) as own:
                try:
                    self.assertEqual(diag.app_pids(), [own.pid])
                finally:
                    own.stdin.close()
        fake = subprocess.CompletedProcess(["pgrep"], 0, stdout="54321\n", stderr="")
        with mock.patch.object(sc.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(diag.app_pids(), [54321])
            mrun.assert_called_once()

    def test_agent_preflight_gh_api_keepalive_and_mock_safety(self):
        ap = _load("test_w5_ap", "scripts/cmux-next/agent_preflight.py")

        class _H(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, *args):
                pass
            def address_string(self):
                return self.client_address[0]
            def do_GET(self):
                body = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        class _S(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True
            allow_reuse_address = True

        srv = _S(("127.0.0.1", 0), _H)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            url = f"http://127.0.0.1:{port}/repos/o/r"
            self.assertEqual(ap._gh_api("GET", url, "tok", timeout=5), {"ok": True})
            self.assertEqual(ap._gh_api("GET", url, "tok", timeout=5), {"ok": True})
        finally:
            ap._close_gh_conns()
            srv.shutdown()
            srv.server_close()

        class _FakeResp:
            def __enter__(self):
                return self
            def __exit__(self, *a):
                pass
            def read(self):
                return b'{"mocked":1}'

        with mock.patch.object(ap.urllib.request, "urlopen", return_value=_FakeResp()) as mopen:
            self.assertEqual(ap._gh_api("GET", "https://api.github.com/repos/o/r", "tok", timeout=5), {"mocked": 1})
            mopen.assert_called_once()


if __name__ == "__main__":
    unittest.main()
