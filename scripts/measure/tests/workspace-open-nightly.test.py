#!/usr/bin/env python3
from argparse import Namespace
from collections import deque
import importlib.util
import json
from pathlib import Path
from queue import Queue
from tempfile import TemporaryDirectory
from threading import Event
from time import monotonic
import unittest
from unittest.mock import Mock, call, patch


SCRIPT = Path(__file__).resolve().parents[1] / "workspace-open-nightly.py"
SPEC = importlib.util.spec_from_file_location("workspace_open_nightly", SCRIPT)
bench = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bench)


class RelaunchLogTest(unittest.TestCase):
    def test_handoff_reasons_stay_out_of_the_transcript_paint_queue(self):
        messages = [
            "acpmux 41 runs agent launch deny; this app's is allow",
            "acpmux 41 runs in login session 100; this app's is 101",
            "acpmux 41 runs build abc from a replaced bundle; handing off to def",
        ]
        paint = {"category": "chat-open", "eventMessage": "chat-open painted ms=1 seen=true session=fixture"}
        records = [{"category": "agent-pane.acpmux", "eventMessage": message} for message in messages]
        records.append({"category": "agent-pane.acpmux", "eventMessage": "unrelated daemon event"})
        process = Mock(stdout=[json.dumps(record) for record in [*records, paint]])
        events, ready, handoffs = Queue(), Event(), deque(maxlen=12)

        bench.read_log(process, events, ready, handoffs)

        self.assertEqual(list(handoffs), messages)
        self.assertEqual(events.get_nowait(), paint)
        self.assertTrue(events.empty())
        self.assertTrue(ready.is_set())

    def test_paint_timestamp_accepts_unified_log_offsets(self):
        expected = bench.datetime.fromisoformat("2026-12-10T15:18:31.888271+00:00").timestamp()
        for timestamp in (
            "2026-12-10 15:18:31.888271+0000",
            "2026-12-10 15:18:31.888271+00:00",
            "2026-12-10 07:18:31.888271-0800",
        ):
            with self.subTest(timestamp=timestamp):
                events = Queue()
                events.put({
                    "eventMessage": "chat-open painted ms=1 seen=true session=fixture",
                    "timestamp": timestamp,
                })

                paint = bench.wait_for_paint(events, "fixture", expected - 1, monotonic() + 1)

                self.assertEqual(paint["status"], "painted")
                self.assertEqual(paint["paint_epoch"], expected)


class EarlyFailureReportTest(unittest.TestCase):
    @patch.object(bench, "measure_copy", side_effect=RuntimeError("fixture could not start"))
    def test_failure_report_is_written_only_when_measurement_left_no_report(self, measure_copy):
        with TemporaryDirectory() as directory:
            report = Path(directory) / "workspace-open-nightly.json"
            args = Namespace(side=None, report=report, build="1234", source=None, sha256=None)
            with self.assertRaisesRegex(RuntimeError, "fixture could not start"):
                bench.run_measurement(args)

            saved = json.loads(report.read_text())
            self.assertEqual(saved["status"], "failed")
            self.assertEqual(saved["requested_build"], "1234")
            self.assertEqual(saved["error"]["type"], "RuntimeError")
            self.assertEqual(saved["error"]["message"], "fixture could not start")
            self.assertIn("RuntimeError: fixture could not start", saved["error"]["traceback"])

            samples = '{"samples": [{"status": "missing_paint"}]}\n'
            report.write_text(samples)
            with self.assertRaisesRegex(RuntimeError, "fixture could not start"):
                bench.run_measurement(args)
            self.assertEqual(report.read_text(), samples)
            self.assertEqual(measure_copy.call_args_list, [call(args), call(args)])


class NativeWorkspaceFrameTest(unittest.TestCase):
    def setUp(self):
        self.app = Mock()
        self.process = (123, "/tmp/Benchmark.app")
        self.target = "workspace:2"
        self.timings = {"apply_ms": 2.5, "commit_ms": 8.0, "commit_end_ms": 8.4}

    def app_responses(self, switches, focused_target=True):
        self.app.call.side_effect = [
            {"topology": {"focus": {"workspace": "workspace:1"}}},
            {"enabled": True},
            {"recording": True, "switches": []},
            {"recording": False, "switches": switches},
            {"enabled": False},
            {"topology": {"focus": {"workspace": self.target if focused_target else "workspace:1"}}},
        ]

    @patch.object(bench, "action")
    @patch.object(bench, "cpu_sample", return_value=(1, {456: 2}))
    @patch.object(bench, "finish_native_cpu_window", return_value={"cpu_window_ms": 1002})
    def test_single_commit_for_selected_workspace(self, finish, _cpu, action):
        self.app_responses([self.timings])
        result = bench.select_native_frame(self.app, self.target, self.process)
        self.assertEqual(result, {
            "status": "native_frame",
            "native_apply_ms": 2.5,
            "native_commit_ms": 8.0,
            "native_commit_end_ms": 8.4,
            "cpu_window_ms": 1002,
        })
        finish.assert_called_once()
        self.assertEqual(finish.call_args.args[:2], (self.process, (1, {456: 2})))
        action.assert_called_once_with(
            self.app, "goToWorkspace", workspace=self.target, focus=True, wait=False,
        )
        self.assertEqual(self.app.call.call_args_list[2:5], [
            call("perf.workspace_switch", {"action": "start"}, timeout=5),
            call("perf.workspace_switch", {"action": "stop"}, timeout=5),
            call("perf.probes.enable", {"on": False}, timeout=5),
        ])

    @patch.object(bench, "action")
    @patch.object(bench, "cpu_sample")
    @patch.object(bench, "finish_native_cpu_window", return_value={})
    def test_invalid_or_ambiguous_measurements_fail(self, _finish, _cpu, _action):
        for switches, focused_target, error in [
            ([], True, "exactly one"),
            ([self.timings, self.timings], True, "exactly one"),
            ([{**self.timings, "apply_ms": True}], True, "invalid timings"),
            ([{**self.timings, "commit_ms": 9}], True, "did not establish the target"),
            ([self.timings], False, "did not establish the target"),
        ]:
            with self.subTest(switches=switches, focused_target=focused_target):
                self.app.call.reset_mock()
                self.app_responses(switches, focused_target)
                with self.assertRaisesRegex(RuntimeError, error):
                    bench.select_native_frame(self.app, self.target, self.process)
                self.app.call.assert_any_call("perf.probes.enable", {"on": False}, timeout=5)

    @patch.object(bench, "action", side_effect=RuntimeError("selection failed"))
    @patch.object(bench, "cpu_sample")
    def test_disables_probes_when_selection_fails(self, _cpu, _action):
        self.app_responses([])
        self.app.call.side_effect = [
            *list(self.app.call.side_effect)[:3], {"enabled": False},
        ]
        with self.assertRaisesRegex(RuntimeError, "selection failed"):
            bench.select_native_frame(self.app, self.target, self.process)
        self.assertEqual(
            self.app.call.call_args, call("perf.probes.enable", {"on": False}, timeout=5),
        )

    @patch.object(bench, "cpu_sample", return_value=(3, {456: 5}))
    @patch.object(bench.time, "sleep")
    @patch.object(bench.time, "monotonic")
    def test_same_fixed_cpu_window_rejects_deadline_overrun(self, clock, sleep, _cpu):
        clock.side_effect = [10.25, 11.02, 10.25, 11.25]
        sample = bench.finish_native_cpu_window(self.process, (1, {456: 2}), 10)
        self.assertEqual(sample["cpu_window_ms"], 1020)
        sleep.assert_called_once_with(0.75)
        with self.assertRaisesRegex(RuntimeError, "missed the fixed window"):
            bench.finish_native_cpu_window(self.process, (1, {456: 2}), 10)


if __name__ == "__main__":
    unittest.main()
