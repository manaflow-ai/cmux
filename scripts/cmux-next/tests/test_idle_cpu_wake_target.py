#!/usr/bin/env python3
"""idle_cpu.py --wake-trace-target acpmux-daemon: the System Trace names the threads of the busiest acpmux
daemon, not the app's. An idle acpmux daemon woke 11.4 times a second against a 1.0/s budget (cmux20-bench,
2026-11-28, feat-cmux-next c640105a) and the trace could only look at the app.
Run: python3 -I scripts/cmux-next/tests/test_idle_cpu_wake_target.py (not a CI job)."""
import ctypes, os, sys, unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
if sys.platform == "darwin":
    import idle_cpu  # noqa: E402
else:
    with mock.patch.object(ctypes, "CDLL", mock.MagicMock()):
        import idle_cpu  # noqa: E402

ROWS = [
    {"kind": "app", "pid": 10, "wakeups_per_s": 2.5},
    {"kind": "acpmux-daemon", "pid": 20, "wakeups_per_s": 0.0},
    {"kind": "acpmux-daemon", "pid": 21, "wakeups_per_s": 11.4},
    {"kind": "acpmux-daemon", "pid": 22, "wakeups_per_s": 10.9},
    {"kind": "tui-daemon", "pid": 30, "wakeups_per_s": 0.2},
]


class WakeTarget(unittest.TestCase):
    def test_the_app_by_default(self):
        args = idle_cpu.parse_args(["--app", "/x.app"])
        self.assertEqual(idle_cpu.wake_trace_pid(args.wake_trace_target, 10, ROWS), (10, "app"))

    def test_the_busiest_daemon_of_a_kind(self):
        args = idle_cpu.parse_args(["--app", "/x.app", "--wake-trace-target", "acpmux-daemon"])
        self.assertEqual(idle_cpu.wake_trace_pid(args.wake_trace_target, 10, ROWS), (21, "acpmux-daemon"))

    def test_a_kind_with_no_process_is_the_app(self):
        self.assertEqual(idle_cpu.wake_trace_pid("tui-daemon-chief", 10, ROWS), (10, "app"))

    def test_the_option_is_one_of_the_kinds(self):
        with self.assertRaises(SystemExit), mock.patch("sys.stderr"):
            idle_cpu.parse_args(["--app", "/x.app", "--wake-trace-target", "nope"])


if __name__ == "__main__":
    unittest.main()
