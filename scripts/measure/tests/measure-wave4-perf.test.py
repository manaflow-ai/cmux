#!/usr/bin/env python3
"""Parity and mock-safety tests for scripts/measure/ Wave 4 optimizations."""
from __future__ import annotations

import importlib.util
import os
from pathlib import Path
import sys
import tempfile
import time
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


def _write_proc_entry(
    proc: Path,
    pid: int,
    comm: str,
    ppid: int,
    pgid: int,
    utime: int,
    stime: int,
    starttime: int,
    rss_pages: int,
    cmdline: bytes,
) -> None:
    d = proc / str(pid)
    d.mkdir(parents=True, exist_ok=True)
    fields = [
        "S", str(ppid), str(pgid), "1", "0", "-1", "0",
        "0", "0", "0", "0",
        str(utime), str(stime), "0", "0",
        "20", "0", "1", "0", str(starttime), "4096", str(rss_pages),
    ]
    (d / "stat").write_bytes(f"{pid} ({comm}) {' '.join(fields)}\n".encode("ascii"))
    (d / "comm").write_bytes((comm + "\n").encode("ascii"))
    (d / "cmdline").write_bytes(cmdline)


class MeasureWave4PerfTests(unittest.TestCase):
    def test_hub_link_proof_proc_and_lsof(self):
        mod = _load("test_w4_hlp", "scripts/measure/hub-link-proof.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            (proc / "net").mkdir(parents=True)
            _write_proc_entry(proc, 100, "ssh", 1, 100, 0, 0, 10, 50, b"ssh\x00-N\x00hub\x00")
            _write_proc_entry(proc, 101, "kworker", 2, 0, 0, 0, 1, 0, b"")
            (proc / "100" / "fd").mkdir()
            os.symlink("socket:[12345]", proc / "100" / "fd" / "3")
            # 10.0.0.1 = 0100000A in little-endian hex, port 22 = 0016
            (proc / "net" / "tcp").write_text(
                "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
                "   0: 0100007F:9999 0100000A:0016 01 00000000:00000000 00:00000000 00000000  1000        0 12345\n"
            )
            procs = mod.read_procs_linux(str(proc))
            self.assertEqual(procs, [{"pid": 100, "ppid": 1, "argv": ["ssh", "-N", "hub"]}])
            socks = mod.read_sockets_linux([100], str(proc))
            self.assertEqual(socks, [(100, "10.0.0.1", 22)])

            lsof = mod.parse_lsof("p100\ncssh\nn127.0.0.1:5000->10.0.0.1:22\n")
            self.assertEqual(lsof, [(100, "ssh", "10.0.0.1", 22)])

    def test_ext_rows_nightly_proc_and_apps_state_dirs(self):
        mod = _load("test_w4_ern", "scripts/measure/ext-rows-nightly.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            proc = root / "proc"
            (proc / "net").mkdir(parents=True)
            state_dir = root / "state"
            state_dir.mkdir()
            (state_dir / "apps.json").write_text("{}")
            db_path = state_dir / "session.sqlite3"
            db_path.write_text("")
            sock = "/tmp/cmux-test-w4.sock"
            (proc / "net" / "unix").write_text(
                "Num RefCount Protocol Flags Type St Inode Path\n"
                f"0000: 00000002 00000000 00010000 0001 01 99887 {sock}\n"
            )
            fd_dir = proc / "420" / "fd"
            fd_dir.mkdir(parents=True)
            os.symlink("socket:[99887]", fd_dir / "3")
            os.symlink(str(db_path), fd_dir / "4")
            self.assertEqual(mod._proc_unix_socket_pids(sock, str(proc)), [420])
            self.assertEqual(mod._proc_open_state_dirs(sock, str(proc)), [state_dir])

            # apps_state_dirs parity with os.walk fallback
            sup = root / "sup"
            d_ok = sup / "cmux-next" / "builds" / "k1" / "tui" / "s1"
            d_ok.mkdir(parents=True)
            (d_ok / "apps.json").write_text(f'{{"id":"{mod.CUSTOMIZE_APP}"}}')
            d_skip = sup / "cmux-next" / "node_modules" / "pkg"
            d_skip.mkdir(parents=True)
            (d_skip / "apps.json").write_text(f'{{"id":"{mod.CUSTOMIZE_APP}"}}')
            orig_sr = mod.support_roots
            mod.support_roots = lambda: [sup]
            try:
                since = time.time() - 60
                fast = mod.apps_state_dirs(since)
                orig_walk = os.walk
                with mock.patch.object(mod.os, "walk", side_effect=orig_walk):
                    slow = mod.apps_state_dirs(since)
                self.assertEqual(fast, [d_ok])
                self.assertEqual(fast, slow)
            finally:
                mod.support_roots = orig_sr

        fake = mock.Mock(stdout="555\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(mod.daemon_pids("/tmp/x.sock"), [555])
            mrun.assert_called_once()

    def test_cloud_move_matrix_proc_and_newest_jsonl(self):
        mod = _load("test_w4_cmm", "scripts/measure/cloud-move-matrix.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            proc = root / "proc"
            proc.mkdir()
            (proc / "uptime").write_text("500.00 100.00\n")
            _write_proc_entry(proc, 300, "claude", 1, 300, 0, 0, int(100 * mod._CLK_TCK), 20,
                              b"/usr/bin/claude\x00--resume\x00sess-abc\x00")
            _write_proc_entry(proc, 301, "python3", 1, 301, 0, 0, int(100 * mod._CLK_TCK), 20,
                              b"/usr/bin/python3\x00app.py\x00")
            lines = mod._proc_agent_ps_lines("sess-abc", str(proc))
            self.assertEqual(len(lines), 1)
            self.assertIn("claude --resume (this chat)", lines[0])

            sess = root / "sessions"
            (sess / "a").mkdir(parents=True)
            for i in range(8):
                p = sess / "a" / f"f{i}.jsonl"
                p.write_text("x" * (i + 1))
                os.utime(p, (1000 + i, 1000 + i))
            hits = mod._newest_jsonl(sess, limit=3)
            self.assertEqual([p.name for p, _ in hits], ["f5.jsonl", "f6.jsonl", "f7.jsonl"])
            self.assertEqual([sz for _, sz in hits], [6, 7, 8])

        fake = mock.Mock(stdout=" 300 1 01:00 S /usr/bin/codex resume sess-z\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(mod._agent_ps_lines("sess-z"), ["300 1 01:00 S codex --resume (this chat)"])
            mrun.assert_called_once()

    def test_mcp_fanout_proc_and_tree(self):
        mod = _load("test_w4_mf", "scripts/measure/mcp-fanout.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            proc.mkdir()
            _write_proc_entry(proc, 500, "acpmux", 1, 500, 120, 30, 10, 40, b"/bin/acpmux\x00daemon\x00")
            _write_proc_entry(proc, 501, "node", 500, 500, 10, 5, 20, 80, b"node\x00server.js\x00")
            table = mod._proc_ps_table(str(proc))
            self.assertEqual(table[500][0], 1)
            self.assertEqual(table[500][1], 40 * mod._PAGE_KIB)
            self.assertAlmostEqual(table[500][2], 150.0 / mod._CLK_TCK)
            self.assertEqual(table[500][3], "/bin/acpmux daemon")
            self.assertEqual(mod.tree(table, [500]), [500, 501])

        fake = mock.Mock(stdout=" 10 1 512 00:00:05 /bin/acpmux daemon\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(mod.ps_table(), {10: (1, 512, 5.0, "/bin/acpmux daemon")})
            mrun.assert_called_once()

    def test_force_quit_hosts_proc_and_keep_logs(self):
        mod = _load("test_w4_fq", "scripts/measure/force_quit_hosts.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            proc = root / "proc"
            proc.mkdir()
            _write_proc_entry(proc, 700, "cmux-host", 10, 700, 0, 0, 1, 20, b"cmux-host\x00")
            self.assertEqual(mod._proc_command_of(700, str(proc)), "cmux-host")
            self.assertEqual(mod._proc_process_rows([700, 701], str(proc)), {700: "10 700 cmux-host"})

            home = root / "home"
            dest = root / "dest"
            (home / "sub").mkdir(parents=True)
            (home / "sub" / "daemon.log").write_text("hello")
            (home / "sub" / "ignore.txt").write_text("nope")
            os.symlink(home / "sub" / "daemon.log", home / "sub" / "link.log")
            self.assertEqual(mod.keep_logs(home, dest), 1)
            self.assertEqual((dest / "sub" / "daemon.log").read_text(), "hello")
            self.assertFalse((dest / "sub" / "link.log").exists())

        fake_cmd = mock.Mock(stdout="/usr/bin/foo\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake_cmd) as mrun:
            self.assertEqual(mod.command_of(700), "foo")
            mrun.assert_called_once()

        fake_rows = mock.Mock(stdout=" 700 10 700 /usr/bin/foo\n")
        with mock.patch.object(mod.subprocess, "run", return_value=fake_rows) as mrun:
            self.assertEqual(mod.process_rows([700]), {700: "10 700 foo"})
            mrun.assert_called_once()

    def test_cloud_mvp_readback_proc_and_mocks(self):
        mod = _load("test_w4_cmr", "scripts/measure/cloud-mvp-nightly-readback.py")
        with tempfile.TemporaryDirectory() as td:
            proc = Path(td) / "proc"
            proc.mkdir()
            _write_proc_entry(proc, 800, "cmux-tui", 1, 800, 0, 0, 1, 20, b"/App/Contents/Resources/bin/cmux\x00daemon\x00")
            _write_proc_entry(proc, 801, "other", 1, 801, 0, 0, 1, 20, b"/usr/bin/python3\x00x.py\x00")
            rows = mod._proc_cmux_daemon_rows(str(proc))
            self.assertEqual(rows, ["800 1 /App/Contents/Resources/bin/cmux daemon"])

        with mock.patch.object(mod, "_run", return_value=" 800 1 /App/bin/cmux daemon\n 801 1 /usr/bin/cat\n") as mrun:
            self.assertEqual(mod._cmux_daemon_ps_rows(), ["800 1 /App/bin/cmux daemon"])
            mrun.assert_called_once()


if __name__ == "__main__":
    unittest.main()
