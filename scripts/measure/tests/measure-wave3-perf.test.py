#!/usr/bin/env python3
"""Parity and mock-safety tests for scripts/measure/ Wave 3 optimizations."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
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
    # /proc/<pid>/stat: pid (comm) state ppid pgrp session tty tpgid flags minflt cminflt majflt cmajflt utime stime cutime cstime priority nice threads itreal starttime vsize rss
    fields = [
        "S", str(ppid), "1", "1", "0", "-1", "0",
        "0", "0", "0", "0",
        str(utime), str(stime), "0", "0",
        "20", "0", "1", "0", "100", "4096", str(rss_pages),
    ]
    (d / "stat").write_bytes(f"{pid} ({comm}) {' '.join(fields)}\n".encode("ascii"))
    (d / "cmdline").write_bytes(cmdline)


class MeasureWave3PerfTests(unittest.TestCase):
    def test_claude_vs_acpmux_proc_and_mocks(self):
        mod = _load("test_w3_cva", "scripts/measure/claude-vs-acpmux.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            proc.mkdir()
            _write_proc_entry(proc, 100, "claude (bin)", 1, 150, 50, 250, b"/usr/bin/claude\x00--name\x00sess-42\x00")
            _write_proc_entry(proc, 101, "acpmux", 100, 10, 5, 50, b"/usr/local/bin/acpmux\x00--name\x00sess-42\x00")
            _write_proc_entry(proc, 102, "child", 101, 20, 10, 10, b"echo\x00hi\x00")
            (proc / "self").mkdir()

            table = mod._proc_ps(str(proc))
            self.assertEqual(set(table.keys()), {100, 101, 102})
            self.assertEqual(table[100][0], 1)
            self.assertEqual(table[100][1], 250 * mod._PAGE_KIB)
            self.assertAlmostEqual(table[100][2], 200.0 / mod._CLK_TCK)

            s = mod.Sampler([100])
            self.assertEqual(s.tree(table), {100, 101, 102})

            self.assertEqual(mod._proc_harness_pids("sess-42", str(proc)), [100])

            bin_path = Path(td) / "sample.bin"
            payload = b"hello-cmux-measure-wave3" * 2048
            bin_path.write_bytes(payload)
            ident = mod.file_identity(str(bin_path))
            self.assertEqual(ident["sha256"], hashlib.sha256(payload).hexdigest())

        fake_ps = mock.Mock(stdout="  42   1  1024  00:01:02\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mrun:
            res = mod._ps()
            self.assertEqual(res, {42: (1, 1024, 62.0)})
            mrun.assert_called_once()

        fake_hp = mock.Mock(stdout="  77 /usr/bin/claude --name demo\n  78 /bin/acpmux --name demo\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake_hp) as mrun:
            self.assertEqual(mod._harness_pids("demo"), [77])
            mrun.assert_called_once()

    def test_mcp_share_proc_and_mocks(self):
        mod = _load("test_w3_mcp", "scripts/measure/mcp-share.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            proc.mkdir()
            _write_proc_entry(proc, 200, "sh", 1, 0, 0, 10, b"sh\x00-c\x00node srv.js\x00")
            _write_proc_entry(proc, 201, "node", 200, 0, 0, 30, b"node\x00/opt/mcp-marker/srv.js\x00")
            _write_proc_entry(proc, 202, "npx", 200, 0, 0, 20, b"npx\x00mcp-marker\x00")

            total_kb, count, seen = mod._proc_tree_rss_kb([200], str(proc))
            self.assertEqual(seen, {200, 201, 202})
            self.assertEqual(count, 3)
            self.assertEqual(total_kb, 60 * mod._PAGE_KIB)
            self.assertEqual(mod._proc_count_servers({200, 201, 202}, "mcp-marker", str(proc)), 1)

        fake_ps = mock.Mock(stdout=" 300 1 512\n 301 300 256\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mrun:
            self.assertEqual(mod.tree_rss_kb([300]), (768, 2, {300, 301}))
            mrun.assert_called_once()

        fake_cmd = mock.Mock(stdout="node server.js my-mark\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake_cmd) as mrun:
            self.assertEqual(mod.count_servers({301}, "my-mark"), 1)
            mrun.assert_called_once()

    def test_chat_disk_growth_parity(self):
        cdg = _load("test_w3_cdg", "scripts/measure/chat-disk-growth.py")
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            sid = "019a0000-0000-7000-8000-000000000011"
            chat = home / "sessions" / sid
            (chat / "events").mkdir(parents=True)
            (chat / "cold-segments").mkdir(parents=True)
            (chat / "session.json").write_text('{"ok":true}\n')
            (chat / "events" / "000001.ndjson").write_text('{"seq":1}\n')
            (chat / "events" / "000001.cold.idx").write_text(json.dumps({"rawLen": 500, "compLen": 120}))
            (chat / "cold-segments" / "000001.zst").write_bytes(b"zstddata")
            # Symlink to dir must not be descended into or counted as a file.
            os.symlink(chat / "events", chat / "events_link")

            fast_du = cdg.du(str(home))
            fast_fg = cdg.file_groups(str(home))
            fast_parts = cdg.chat_parts(str(chat))

            orig_walk = os.walk
            with mock.patch.object(cdg.os, "walk", side_effect=orig_walk):
                self.assertEqual(fast_du, cdg.du(str(home)))
                self.assertEqual(fast_fg, cdg.file_groups(str(home)))
                self.assertEqual(fast_parts, cdg.chat_parts(str(chat)))

    def test_hook_context_window_paths_and_freeze(self):
        mod = _load("test_w3_hcw", "scripts/measure/hook-context-window.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "a" / "b").mkdir(parents=True)
            (root / "a" / "one.jsonl").write_text("{}\n")
            (root / "a" / "b" / "two.jsonl").write_text("{}\n")
            (root / "a" / "b" / "skip.txt").write_text("x\n")
            self.assertEqual(mod._jsonl_paths(root), sorted(root.rglob("*.jsonl")))

        start = mod.timestamp("2026-11-27T00:00:10Z")
        end = mod.timestamp("2026-11-27T00:00:20Z")
        blob = b'{"timestamp":"2026-11-27T00:00:12Z"}\n{"type":"compact_boundary"}\n'
        kept, in_win, counts = mod.freeze(blob, start, end)
        self.assertTrue(in_win)
        self.assertEqual(kept, b'{"timestamp":"2026-11-27T00:00:12Z"}\n')
        self.assertEqual(counts, {"input_records": 2, "omitted_untimed": 1, "omitted_untimed_compactions": 1})

    def test_codex_pool_proc_pgrep_and_ppid(self):
        mod = _load("test_w3_cp", "scripts/measure/codex-pool.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            proc.mkdir()
            _write_proc_entry(proc, 400, "node", 1, 0, 0, 10, b"node\x00codex\x00--listen\x00unix:///tmp/p/k0.sock\x00")
            _write_proc_entry(proc, 401, "codex-bin", 400, 0, 0, 20, b"codex-bin\x00--listen\x00unix:///tmp/p/k0.sock\x00")
            _write_proc_entry(proc, 402, "keeper", 1, 0, 0, 5, b"acpmux\x00codex-pool-serve\x00/tmp/p\x00")
            p1 = mod.re.compile(rb"listen unix:///tmp/p")
            p2 = mod.re.compile(rb"codex-pool-serve /tmp/p")
            self.assertEqual(mod._linux_pgrep_f((p1, p2), (b"/tmp/p",), str(proc)), [400, 401, 402])
            self.assertEqual(mod._linux_ppid(401, str(proc)), 400)
            self.assertEqual(mod._linux_ppid(400, str(proc)), 1)

        fake_pg = mock.Mock(stdout="501\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake_pg) as mrun:
            self.assertEqual(mod._pgrep_sock_pids("k0"), [501])
            mrun.assert_called_once()

    def test_hot_apply_nightly_proc_and_mocks(self):
        mod = _load("test_w3_han", "scripts/measure/hot-apply-nightly.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            proc.mkdir()
            _write_proc_entry(proc, 600, "cmux-app", 1, 0, 0, 100, b"/App/cmux\x00--flag\x00")
            _write_proc_entry(proc, 601, "kworker/0:1", 2, 0, 0, 0, b"")
            rows = mod._proc_rows(str(proc))
            by_pid = {r[0]: r for r in rows}
            self.assertEqual(by_pid[600], (600, 1, "cmux-app", "/App/cmux --flag"))
            self.assertEqual(by_pid[601], (601, 2, "kworker/0:1", "[kworker/0:1]"))

        fake_ps = mock.Mock(stdout="  700   1 /App/cmux --serve\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake_ps) as mrun:
            self.assertEqual(mod.processes(), [{"pid": 700, "ppid": 1, "command": "/App/cmux --serve"}])
            mrun.assert_called_once()


if __name__ == "__main__":
    unittest.main()
