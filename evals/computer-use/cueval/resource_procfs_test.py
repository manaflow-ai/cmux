# SPDX-License-Identifier: MIT
import select
import subprocess
import sys
import unittest
from unittest.mock import patch

if __package__:
    from . import resource_bench as meter
else:  # Changed test files CI invokes this file directly.
    import resource_bench as meter


def stat_row(pid=12, *, name="fixture ) with spaces", state="S", user=3, system=2,
             start=987654, rss=13):
    # Fields 3 through 24 (inclusive), matching Linux proc_pid_stat.
    fields = [state] + ["0"] * 21
    for index, value in ((11, user), (12, system), (19, start), (21, rss)):
        fields[index] = str(value)
    return f"{pid} ({name}) {' '.join(fields)}\n"


class ProcfsAccountingTests(unittest.TestCase):
    def test_tick_precision_and_start_identity(self):
        result = meter.parse_linux_stat(stat_row(), 12, 100, 4096)
        self.assertEqual(result, {"start": "linux:987654", "cpu_seconds": 0.05,
                                  "rss_bytes": 13 * 4096})
        changed = meter.parse_linux_stat(stat_row(start=987655, user=4), 12, 100, 4096)
        self.assertNotEqual(changed["start"], result["start"])
        self.assertAlmostEqual(changed["cpu_seconds"] - result["cpu_seconds"], 0.01)

    def test_invalid_and_exited_rows_fail(self):
        for text in (stat_row(pid=13), "12 (fixture) S 0", stat_row(state="Z"),
                     stat_row(user=-1), stat_row(system=-1), stat_row(start=-1), stat_row(rss=-1)):
            with self.subTest(text=text), self.assertRaises(ValueError):
                meter.parse_linux_stat(text, 12, 100, 4096)

    def test_linux_reads_only_selected_workers(self):
        def read_text(path, **kwargs):
            pid = int(path.parent.name)
            self.assertEqual(path.name, "stat")
            self.assertIn(pid, (12, 34))
            return stat_row(pid=pid, start=pid)
        with (patch.object(sys, "platform", "linux"),
              patch.object(meter.os, "sysconf", side_effect=lambda k: {"SC_CLK_TCK": 100,
                                                                      "SC_PAGE_SIZE": 4096}[k]),
              patch.object(meter.Path, "read_text", autospec=True, side_effect=read_text) as read,
              patch.object(meter.subprocess, "run") as ps):
            rows = meter.read_snapshot({12, 34})
        self.assertEqual(set(rows), {12, 34})
        self.assertEqual(read.call_count, 2)
        ps.assert_not_called()

    def test_macos_keeps_ps_accounting(self):
        with (patch.object(sys, "platform", "darwin"),
              patch.object(meter.subprocess, "run") as ps):
            ps.return_value.stdout = "12 Mon Dec 14 10:11:12 2026 0:00.15 13\n"
            result = meter.read_snapshot({12})
        self.assertEqual(result[12]["cpu_seconds"], 0.15)
        self.assertEqual(result[12]["rss_bytes"], 13 * 1024)
        ps.assert_called_once()

    @unittest.skipUnless(sys.platform.startswith("linux"), "requires Linux procfs")
    def test_owned_child_subsecond_cpu_delta(self):
        # Explicitly owned process, gated by stdin so both samples surround
        # the same CPU-bound work; no arbitrary process discovery.
        code = ("import sys,time; print('ready',flush=True); sys.stdin.readline(); "
                "start=time.process_time(); "
                "exec('while time.process_time()-start<0.12:\\n pass'); "
                "print('done',flush=True); sys.stdin.readline()")
        child = subprocess.Popen([sys.executable, "-c", code], stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, text=True)
        def receive():
            ready, _, _ = select.select([child.stdout], [], [], 5)
            self.assertTrue(ready, "owned child did not respond")
            return child.stdout.readline().strip()

        try:
            self.assertEqual(receive(), "ready")
            before = meter.read_snapshot({child.pid})[child.pid]
            child.stdin.write("go\n")
            child.stdin.flush()
            self.assertEqual(receive(), "done")
            after = meter.read_snapshot({child.pid})[child.pid]
            self.assertEqual(before["start"], after["start"])
            self.assertGreaterEqual(after["cpu_seconds"] - before["cpu_seconds"], 0.05)
            self.assertGreater(after["rss_bytes"], 0)
        finally:
            child.terminate()
            child.wait(timeout=5)
            child.stdin.close()
            child.stdout.close()


if __name__ == "__main__":
    unittest.main()
