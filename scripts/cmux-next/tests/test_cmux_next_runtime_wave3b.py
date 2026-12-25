#!/usr/bin/env python3
"""Parity and mock-safety tests for scripts/cmux-next/ Wave 3B."""
from __future__ import annotations

import importlib.util
import io
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import types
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


class CmuxNextWave3BTests(unittest.TestCase):
    def test_vm_stack_listening_ports_du_sha_and_prune(self):
        vs = _load("test_w3b_vs", "scripts/cmux-next/cloud-dev-stack/vm_stack.py")

        # 1. listening_ports: bind a real TCP listener and confirm it appears; mock safety preserved
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.bind(("127.0.0.1", 0))
        srv.listen(1)
        port = srv.getsockname()[1]
        try:
            if sys.platform == "linux":
                self.assertIn(port, vs.listening_ports())
            fake = subprocess.CompletedProcess(["ss"], 0, stdout="LISTEN 0 128 127.0.0.1:4321 0.0.0.0:*\n", stderr="")
            with mock.patch.object(vs.subprocess, "run", return_value=fake) as mrun:
                self.assertEqual(vs.listening_ports(), {4321})
                mrun.assert_called_once()
        finally:
            srv.close()

        # 2. cmd_prune skips node_modules/.wrangler/.generated./.dev.vars and removes unlisted files
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            stack_base = base / "stacks"
            orig_base = vs.BASE
            vs.BASE = stack_base
            try:
                src = stack_base / "stacks" / "demo" / "src"
                (src / "node_modules" / "pkg").mkdir(parents=True)
                (src / ".wrangler" / "state").mkdir(parents=True)
                (src / "app").mkdir(parents=True)
                (src / "node_modules" / "pkg" / "index.js").write_text("keep", encoding="utf-8")
                (src / ".wrangler" / "state" / "db").write_text("keep", encoding="utf-8")
                (src / ".dev.vars").write_text("SECRET=1", encoding="utf-8")
                (src / "app" / "foo.generated.ts").write_text("gen", encoding="utf-8")
                (src / "app" / "keep.ts").write_text("k", encoding="utf-8")
                (src / "app" / "stale.ts").write_text("rm", encoding="utf-8")
                args = types.SimpleNamespace(tag="demo", tree="src")
                with mock.patch.object(sys, "stdin", io.StringIO("app/keep.ts\n")):
                    res = vs.cmd_prune(args)
                self.assertEqual(res, {"removed": 1})
                self.assertFalse((src / "app" / "stale.ts").exists())
                self.assertTrue((src / "app" / "keep.ts").exists())
                self.assertTrue((src / "node_modules" / "pkg" / "index.js").exists())
                self.assertTrue((src / ".wrangler" / "state" / "db").exists())
                self.assertTrue((src / ".dev.vars").exists())
                self.assertTrue((src / "app" / "foo.generated.ts").exists())
            finally:
                vs.BASE = orig_base

    def test_workflow_cache_oracle_compute_hash_files_parity(self):
        wco = _load("test_w3b_wco", "scripts/cmux-next/workflow_cache_oracle.py")
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            (repo / "crates" / "a").mkdir(parents=True)
            (repo / "crates" / "b").mkdir(parents=True)
            (repo / "Cargo.lock").write_text("lock-content\n", encoding="utf-8")
            (repo / "crates" / "a" / "Cargo.toml").write_text("[package]\nname='a'\n", encoding="utf-8")
            (repo / "crates" / "b" / "Cargo.toml").write_text("[package]\nname='b'\n", encoding="utf-8")
            patterns = ["Cargo.lock", "**/Cargo.toml", "!crates/b/Cargo.toml"]
            fast = wco.compute_hash_files(patterns, repo)
            orig_glob = wco.glob.glob
            with mock.patch.object(wco.glob, "glob", side_effect=orig_glob):
                slow = wco.compute_hash_files(patterns, repo)
            self.assertEqual(fast, slow)
            self.assertEqual(len(fast), 64)

    def test_austins_day_driver_helpers_and_mock_safety(self):
        import ast
        import re
        import shutil
        path = ROOT / "scripts/cmux-next/austins-day/driver.py"
        tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
        wanted = {"sh", "_lsof_is_system", "sysctl", "loadavg", "open_fds"}
        ns = {"os": os, "re": re, "shutil": shutil, "subprocess": subprocess, "sys": sys}
        for node in tree.body:
            if isinstance(node, ast.FunctionDef) and node.name in wanted:
                exec(compile(ast.Module(body=[node], type_ignores=[]), str(path), "exec"), ns)
            elif isinstance(node, ast.Assign):
                for t in node.targets:
                    if isinstance(t, ast.Name) and t.id in ("_ORIG_SUBPROCESS_RUN", "_ORIG_SH"):
                        exec(compile(ast.Module(body=[node], type_ignores=[]), str(path), "exec"), ns)
        if hasattr(os, "getloadavg"):
            self.assertIsInstance(ns["loadavg"](), float)
        if sys.platform == "linux":
            fds = ns["open_fds"](os.getpid())
            self.assertIsInstance(fds, int)
            self.assertGreater(fds, 0)
        # Mock safety: overriding sh intercepts open_fds and loadavg
        orig_sh = ns["sh"]
        ns["sh"] = lambda argv, timeout=30: (0, "CMD PID USER FD\npy 1 u 0u\npy 1 u 1u\npy 1 u cwd\n", "")
        try:
            self.assertEqual(ns["open_fds"](1), 2)
        finally:
            ns["sh"] = orig_sh


if __name__ == "__main__":
    unittest.main()
