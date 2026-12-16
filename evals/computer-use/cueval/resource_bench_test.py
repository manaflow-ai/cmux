# SPDX-License-Identifier: MIT
import subprocess
import sys
import unittest
import weakref
from unittest.mock import patch

if __package__:
    from . import resource_bench as meter
    from .resource_bench import cpu_seconds, measure, parse_ps, summarize
else:  # Changed test files CI invokes this file directly.
    import resource_bench as meter
    from resource_bench import cpu_seconds, measure, parse_ps, summarize


class ResourceBenchTests(unittest.TestCase):
    def test_cpu_clock_formats(self):
        self.assertEqual(cpu_seconds("0:12.50"), 12.5)
        self.assertEqual(cpu_seconds("02:03:04"), 7384)
        self.assertEqual(cpu_seconds("1-02:03:04"), 93784)

    def test_complete_explicit_process_set(self):
        line = "123 Mon Dec 14 10:11:12 2026 00:01:02 10"
        self.assertEqual(parse_ps(line, {123})[123]["rss_bytes"], 10240)
        for output, pids in [(line, {123, 456}), (line + "\n" + line, {123}), (line, {456})]:
            with self.assertRaises(ValueError):
                parse_ps(output, pids)

    def test_report_uses_simultaneous_rss_peak_and_cpu_delta(self):
        def sample(cpu_a, rss_a, cpu_b, rss_b):
            return {1: {"start": "a", "cpu_seconds": cpu_a, "rss_bytes": rss_a},
                    2: {"start": "b", "cpu_seconds": cpu_b, "rss_bytes": rss_b}}
        result = summarize([(0, sample(5, 10, 4, 100)), (1, sample(6, 200, 5, 20)),
                            (2, sample(7, 20, 6, 100))])
        self.assertEqual(result["cpu_seconds"], 4)
        self.assertEqual(result["mean_cpu_percent_one_core"], 200)
        self.assertEqual(result["peak_sampled_sum_rss_bytes"], 220)
        self.assertIsNone(result["gpu_utilization_percent"])

    def test_reused_pid_and_counter_reset_fail(self):
        first = {1: {"start": "a", "cpu_seconds": 5, "rss_bytes": 10}}
        for other in ({1: {"start": "b", "cpu_seconds": 6, "rss_bytes": 10}},
                      {1: {"start": "a", "cpu_seconds": 4, "rss_bytes": 10}}, {}):
            with self.assertRaises(ValueError):
                summarize([(0, first), (1, other)])

    def test_summary_accepts_single_pass_samples(self):
        # Generate independent rows once; the meter must not need a list.
        for count in (1, 2, 4, 8, 16, 32):
            def samples():
                for tick in range(64):
                    yield tick, {
                        pid: {"start": str(pid), "cpu_seconds": tick / 2 + pid,
                              "rss_bytes": 100 + (tick + pid) % 8}
                        for pid in range(1, count + 1)
                    }
            expected = summarize(list(samples()))
            self.assertEqual(summarize(samples()), expected)
            self.assertEqual(expected["cpu_seconds"], count * 31.5)
            self.assertEqual(expected["samples"], 64)

    def test_measure_does_not_retain_sample_snapshots(self):
        class Snapshot(dict):
            pass

        class Child:
            returncode = None
            waits = 0

            def wait(self, timeout):
                self.waits += 1
                if self.waits == 128:
                    self.returncode = 0
                    return 0
                raise subprocess.TimeoutExpired("fixture", timeout)

            def poll(self):
                return self.returncode

        references = []
        peak_live = 0

        def snapshot(pids):
            nonlocal peak_live
            tick = len(references)
            rows = Snapshot({
                pid: {"start": str(pid), "cpu_seconds": tick / 2 + pid,
                      "rss_bytes": 100 + (tick + pid) % 8}
                for pid in pids
            })
            references.append(weakref.ref(rows))
            peak_live = max(peak_live, sum(ref() is not None for ref in references))
            return rows

        with (patch.object(meter, "read_snapshot", side_effect=snapshot),
              patch.object(meter.subprocess, "Popen", return_value=Child())):
            report = measure(set(range(1, 33)), ["synthetic"], 0.05, 30)
        self.assertTrue(report["accounting_valid"], report)
        self.assertEqual(report["metrics"]["samples"], 129)
        self.assertEqual(report["metrics"]["cpu_seconds"], 32 * 64)
        self.assertLessEqual(peak_live, 2, "sampling must not retain historical snapshots")

    @unittest.skipUnless(sys.platform.startswith("linux") or sys.platform == "darwin", "requires ps")
    def test_owned_child_smoke(self):
        worker = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        try:
            report = measure({worker.pid}, [sys.executable, "-c", "import time; time.sleep(0.2)"], 0.05, 5)
            self.assertTrue(report["accounting_valid"], report)
            self.assertEqual(report["benchmark_exit_code"], 0)
            self.assertGreater(report["metrics"]["peak_sampled_sum_rss_bytes"], 0)
            self.assertIsNone(worker.poll())
        finally:
            worker.terminate()
            worker.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
