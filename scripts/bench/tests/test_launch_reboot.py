"""Reboot measurements keep synthetic cat and production reader evidence separate."""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchlib.bench import BenchError, Context
from benches.launch_reboot import BENCH


REPORT = {"event": "cmux-launch-preread", "bundle": "/Example App.app", "stop": "byte_cap",
          "total_bytes": 10, "files": [{"status": "read", "bytes": 4}, {"status": "partial", "bytes": 6},
                                       {"status": "not_reached", "bytes": 0}]}
LAUNCH = "LB-LAUNCH arm=preread reboot=3 window_on_screen=420.7 first_frame=null\n"


def report_line(report, reboot=3):
    return f"LB-PREREAD-REPORT reboot={reboot} arm=preread {json.dumps(report)}\n"


class LaunchRebootTests(unittest.TestCase):
    def ingest(self, text):
        ctx = Context(bench=BENCH, build={"channel": "sha", "sha": "a" * 40}, host_role="fleet", args={})
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "after.log"
            path.write_text(text)
            BENCH.ingest(ctx, path)
        return ctx.rows

    def test_production_cost_and_launch(self):
        rows = self.ingest('helper said "unterminated quote\n'
                           'LB-READ reboot=3 arm=read file=cmux wall_ms=12 cpu_ms=6 maxrss=4096\n'
                           + report_line(REPORT)
                           + 'LB-PREREAD reboot=3 arm=preread wall_ms=120 cpu_ms=60 maxrss=1179648\n'
                           + LAUNCH)
        metrics = {row['metric']: row for row in rows}
        self.assertEqual(metrics['preread_cpu_ms']['value'], 60)
        self.assertEqual(metrics['preread_maxrss']['unit'], 'bytes')
        self.assertEqual(metrics['read_wall_ms']['value'], 12)
        self.assertEqual(metrics['read_wall_ms']['labels']['file'], 'cmux')
        self.assertEqual(metrics['window_on_screen']['value'], 420.7)
        self.assertEqual(metrics['preread_cpu_ms']['labels']['arm'], 'preread')
        self.assertNotIn('first_frame', metrics)

    def test_report_required_for_the_same_reboot(self):
        for prefix in ("", report_line(REPORT, reboot=2), "LB-PREREAD-REPORT reboot=3 arm=preread {\n",
                       report_line(REPORT) + LAUNCH):
            with self.subTest(prefix=prefix), self.assertRaises(BenchError):
                self.ingest(prefix + LAUNCH)

    def test_unusable_reads_refused(self):
        for change in ({"stop": "usage"}, {"stop": "no_bundle"}, {"stop": "dry_run"}, {"error": "failed"},
                       {"total_bytes": 0, "files": []}, {"total_bytes": 20}, {"files": None},
                       {"files": [{"status": "error", "bytes": 10}]},
                       {"files": [{"status": "planned", "bytes": 10}]},
                       {"files": [{"status": "missing", "bytes": 10}]},
                       {"total_bytes": True, "files": [{"status": "read", "bytes": True}]}):
            with self.subTest(change=change), self.assertRaises(BenchError):
                self.ingest(report_line({**REPORT, **change}) + LAUNCH)

    def test_real_reads_with_optional_files_and_time_cap(self):
        files = [{"status": "missing", "bytes": 0}, {"status": "read", "bytes": 10}]
        for stop in ("done", "time_cap"):
            rows = self.ingest(report_line({**REPORT, "files": files, "stop": stop}) + LAUNCH)
            self.assertEqual(rows[-1]["value"], 420.7)

    def test_failed_or_incomplete_phase_refused(self):
        for log in ('LB-FAIL reboot=3 no bundled reader\n',
                    'LB-PREREAD reboot=3 arm=preread cpu_ms=60\n'):
            with self.assertRaises(BenchError):
                self.ingest(log)


if __name__ == '__main__':
    unittest.main()
