#!/usr/bin/env python3
"""The pure parts of scripts/cmux-next/session-cost-duress.py: ps parsing, census names, spawns and CPU deltas."""
import importlib.util
import os
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("scd", os.path.join(ROOT, "scripts/cmux-next/session-cost-duress.py"))
scd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scd)


def row(ppid, cpu, cmd):
    return {"ppid": ppid, "cpu_s": cpu, "cmd": cmd}


class SessionCostDuressTests(unittest.TestCase):
    def test_parse_ps_and_cpu_time(self):
        rows = scd.parse_ps("  1     0   1-00:00:01.50 /sbin/launchd\n 42 1 01:02.25 /usr/bin/python3 -u x.py\nbad\n")
        self.assertEqual(rows[1]["cpu_s"], 86401.5)
        self.assertEqual(rows[42], row(1, 62.25, "/usr/bin/python3 -u x.py"))

    def test_census_names_interpreter_scripts(self):
        self.assertEqual(scd.name_of("/usr/bin/python3 -u /x/wip_checkpoint.py --a"), "python3 wip_checkpoint.py")
        self.assertEqual(scd.name_of("/Users/a/.local/bin/python3 /y/slack_mcp.py"), "~/.local/bin/python3 slack_mcp.py")
        self.assertEqual(scd.name_of("python3.12 -c import"), "python3.12 -c")
        self.assertEqual(scd.name_of("/opt/bin/carrier-pipe --x"), "carrier-pipe")
        rows = {1: row(0, 0, "/bin/bash a.sh"), 2: row(1, 0, "/bin/bash a.sh"), 3: row(1, 0, "sleep 1")}
        self.assertEqual(scd.census_of(rows), {"bash a.sh": 2, "sleep": 1})
        self.assertEqual(scd.census_of(rows, {3}), {"sleep": 1})

    def test_descendants(self):
        rows = {1: row(0, 0, "a"), 2: row(1, 0, "b"), 3: row(2, 0, "c"), 4: row(0, 0, "d")}
        self.assertEqual(scd.descendants(rows, {2}), {2, 3})
        self.assertEqual(scd.descendants(rows, {9}), set())

    def test_spawns_and_cpu(self):
        s0 = {1: row(0, 10.0, "daemon")}
        s1 = {1: row(0, 11.0, "daemon"), 5: row(1, 0.5, "/bin/sh -c x")}
        s2 = {1: row(0, 12.0, "daemon"), 6: row(1, 0.2, "git status"), 7: row(0, 0, "other")}
        owned = lambda rows: scd.descendants(rows, {1})
        parent = lambda rows, p: rows[p]["cmd"] if p in rows else "gone"
        got = scd.spawns([s0, s1, s2], 0.5, owned, parent)
        self.assertEqual(got["machine"], 6.0)
        self.assertEqual(got["owned"], 4.0)
        self.assertEqual(got["owned_by_parent"], {"daemon": 4.0})
        used = scd.cpu_used([s0, s1, s2])
        self.assertEqual(used, {1: 2.0, 5: 0.5, 6: 0.2, 7: 0.0})
        self.assertEqual(scd.pct(60, 120), 50.0)

    def test_command_delta(self):
        before = {"commands": {"rows": [{"name": "ping", "kind": "app", "count": 10, "total_ns": 1_000_000}]}}
        after = {"commands": {"rows": [{"name": "ping", "kind": "app", "count": 30, "total_ns": 5_000_000},
                                       {"name": "list", "kind": "cli", "count": 2, "total_ns": 9_000_000},
                                       {"name": "idle", "kind": "app", "count": 0, "total_ns": 0}]}}
        self.assertEqual(scd.command_delta(before, after), [
            {"name": "list", "kind": "cli", "count": 2, "busy_ms": 9.0},
            {"name": "ping", "kind": "app", "count": 20, "busy_ms": 4.0}])
        self.assertEqual(scd.command_delta(None, None), [])

    def test_failed_new_lands_in_report_errors(self):
        import subprocess
        import types
        bm = types.SimpleNamespace(FAKE_AGENT_ID="fake")
        real = scd.acp
        try:
            scd.acp = lambda *a, **k: subprocess.CompletedProcess([], 2, "", "unknown agent fake")
            errors = []
            self.assertIsNone(scd.new_session(bm, None, {}, "hi", errors=errors))
            self.assertEqual(len(errors), 1)
            self.assertIn("exit 2", errors[0])
            self.assertIn("unknown agent fake", errors[0])
            scd.acp = lambda *a, **k: subprocess.CompletedProcess([], 0, '{"sessionId": "s1"}', "")
            self.assertEqual(scd.new_session(bm, None, {}, "hi", errors=errors), "s1")
            self.assertEqual(len(errors), 1)
        finally:
            scd.acp = real


if __name__ == "__main__":
    unittest.main()
