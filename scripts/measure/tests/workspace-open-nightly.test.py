#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import Mock, call, patch


SCRIPT = Path(__file__).resolve().parents[1] / "workspace-open-nightly.py"
SPEC = importlib.util.spec_from_file_location("workspace_open_nightly", SCRIPT)
bench = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bench)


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
