"""Ingest the Nightly smoke report shape with normalized identities and timings."""

from datetime import datetime, timezone
import importlib.util
import json
from pathlib import Path
from queue import Queue
import sys
import tempfile
import time
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from benchlib.bench import BenchError, Context
from benches.workspace_open_nightly import BENCH

FIXTURE = HERE / "fixtures/workspace_open_nightly/report.json"
COMMIT = "a" * 40


class WorkspaceOpenNightlyTests(unittest.TestCase):
    def setUp(self):
        self.ctx = Context(bench=BENCH, build={"sha": COMMIT}, host_role="fleet")

    def ingest_changed(self, report):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "report.json"
            path.write_text(json.dumps(report))
            BENCH.ingest(self.ctx, path)

    def metric(self, name, route):
        return next(row for row in self.ctx.rows if row["metric"] == name and row["labels"].get("route") == route)

    def test_keeps_route_paint_history_and_build_distinct(self):
        BENCH.ingest(self.ctx, FIXTURE)
        peer_paint = self.metric("selection_ms", "loopback_ws_warm")
        self.assertEqual((peer_paint["p50"], peer_paint["p95"], peer_paint["n"]), (220.2, 220.2, 1))
        self.assertEqual(peer_paint["build"], {"channel": "nightly", "version": "1234567890", "sha": COMMIT})
        self.assertEqual(self.metric("history_rpc_ms", "local")["value"], 4)

    def test_timeout_has_no_paint_sample(self):
        report = json.loads(FIXTURE.read_text())
        report["samples"][1] = {"pair": 1, "route": "peer", "status": "paint_timeout", "mark": None,
                                "history_rpc_ms": 5, "history_events": 15}
        self.ingest_changed(report)
        peer = [row for row in self.ctx.rows if row["labels"].get("route") == "loopback_ws_warm"]
        self.assertEqual({row["metric"] for row in peer}, {"paint_timeouts", "history_rpc_ms"})
        self.assertEqual(self.metric("paint_timeouts", "loopback_ws_warm")["value"], 1)

    def test_cold_setup_and_connect_to_paint_are_separate_from_selection(self):
        report = json.loads(FIXTURE.read_text())
        report["remote_route"] = "loopback_ws_cold"
        report["samples"][1].update(report.pop("peer_setup"), workspace_create_ms=15, connect_to_paint_ms=355)
        self.ingest_changed(report)
        self.assertEqual(self.metric("connect_to_paint_ms", "loopback_ws_cold")["p95"], 355)
        self.assertEqual(self.metric("selection_ms", "loopback_ws_cold")["p95"], 220.2)
        self.assertEqual(self.metric("workspace_create_ms", "loopback_ws_cold")["p95"], 15)

    def test_forced_reveal_does_not_count_as_first_paint(self):
        script = HERE.parent.parent / "measure" / "workspace-open-nightly.py"
        spec = importlib.util.spec_from_file_location("workspace_open_nightly_measure", script)
        measure = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(measure)
        warning = "agent pane page did not report its first paint in sight; showing it"
        paint = "chat-open painted ms=16000 session=fixture seen=true"
        begin = time.time()
        for warning_time, expected in ((begin - 1, "painted"), (begin + 1, "paint_forced_reveal")):
            with self.subTest(expected=expected):
                events = Queue()
                for event, timestamp in ((warning, warning_time), (paint, begin + 2)):
                    events.put({"eventMessage": event,
                                "timestamp": datetime.fromtimestamp(timestamp, timezone.utc).isoformat()})
                sample = measure.wait_for_paint(events, "fixture", begin, time.monotonic() + 1)
                self.assertEqual(sample["status"], expected)

        report = json.loads(FIXTURE.read_text())
        report["samples"][1] = {**sample, "pair": 1, "route": "peer", "history_rpc_ms": 5, "history_events": 15}
        self.ingest_changed(report)
        peer_metrics = {row["metric"] for row in self.ctx.rows if row["labels"].get("route") == "loopback_ws_warm"}
        self.assertEqual(peer_metrics, {"paint_timeouts", "paint_forced_reveals", "history_rpc_ms"})
        self.assertEqual(self.metric("paint_forced_reveals", "loopback_ws_warm")["value"], 1)
        self.assertEqual(self.metric("paint_timeouts", "loopback_ws_warm")["value"], 0)

    def test_wrong_build_and_missing_pair_leave_no_rows(self):
        report = json.loads(FIXTURE.read_text())
        report["commit"] = "b" * 40
        with self.assertRaisesRegex(BenchError, "expected source"):
            self.ingest_changed(report)
        report = json.loads(FIXTURE.read_text())
        report["samples"].pop()
        with self.assertRaisesRegex(BenchError, "missing or duplicate samples"):
            self.ingest_changed(report)
        self.assertEqual(self.ctx.rows, [])


if __name__ == "__main__":
    unittest.main()
