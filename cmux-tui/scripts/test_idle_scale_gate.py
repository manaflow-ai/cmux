#!/usr/bin/env python3
"""Tests for idle-scale-gate.py: flat processes and idle CPU pass; a per-session helper or poll fails."""
import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location("gate", Path(__file__).resolve().parent / "idle-scale-gate.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


def step(n, daemon_cpu=0.2, host_cpu=0.0, extra=0, daemons=1, hosts=None, shells=None):
    return {"terminals": n, "roles": {
        "daemon": {"count": daemons, "rss": 30000, "cpu_pct_window": daemon_cpu, "wakeups_per_s": 0},
        "hosts": {"count": n if hosts is None else hosts, "rss": 4000 * n, "cpu_pct_window": host_cpu, "wakeups_per_s": 0},
        "shells": {"count": (n if shells is None else shells) + extra, "rss": 1000 * n, "cpu_pct_window": 0.0, "wakeups_per_s": 0}}}


def judge(*steps, **kw):
    a = gate.main.__globals__["argparse"].Namespace(procs_per_terminal=2, cpu_pct_floor=1.0, cpu_pct_per_terminal=0.02,
                                                    wakeups_floor=50, wakeups_per_terminal=1, standby_hosts=1)
    for k, v in kw.items():
        setattr(a, k, v)
    return gate.judge({"steps": list(steps)}, a)


class Gate(unittest.TestCase):
    def test_flat_passes(self):
        fails, rows = judge(step(1), step(50, daemon_cpu=0.4, host_cpu=0.3))
        self.assertEqual(fails, [])
        self.assertEqual(rows[1]["processes"], 101)

    def test_the_standby_spare_and_a_lazy_first_terminal_pass(self):
        # feat-cmux-next batches 46231028589 and 46246862008: the first step's terminal had not launched its host
        # (1 process), and at 50 the owner kept its one spare host (R81): 51 hosts, 102 processes.
        fails, rows = judge(step(1, hosts=0, shells=0), step(50, hosts=51, shells=50))
        self.assertEqual(fails, [])
        self.assertEqual(rows[1]["processes"], 102)

    def test_a_second_spare_host_fails(self):
        fails, _ = judge(step(1), step(50, hosts=52, shells=50))
        self.assertTrue(any("terminal hosts" in f for f in fails), fails)
        self.assertTrue(any("processes" in f for f in fails), fails)

    def test_helper_per_session_fails(self):
        fails, _ = judge(step(1), step(50, extra=49))
        self.assertTrue(any("processes" in f for f in fails), fails)

    def test_poll_per_session_fails(self):
        # 0.1% per idle session: a 250 ms poll in each host
        fails, _ = judge(step(1), step(50, host_cpu=5.0))
        self.assertTrue(any("idle CPU" in f for f in fails), fails)

    def test_second_daemon_fails(self):
        fails, _ = judge(step(1), step(50, daemons=2))
        self.assertTrue(any("daemon processes" in f for f in fails), fails)

    def test_one_step_or_stopped_fails(self):
        self.assertTrue(judge(step(1))[0])
        fails, _ = gate.judge({"steps": [step(1), step(5)], "stopped": {"reason": "x"}},
                              gate.main.__globals__["argparse"].Namespace(procs_per_terminal=2, cpu_pct_floor=1,
                                                                          cpu_pct_per_terminal=0.02, wakeups_floor=50,
                                                                          wakeups_per_terminal=1, standby_hosts=1))
        self.assertTrue(any("stopped" in f for f in fails))


if __name__ == "__main__":
    unittest.main()
