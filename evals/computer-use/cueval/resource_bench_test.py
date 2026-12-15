# SPDX-License-Identifier: MIT
import subprocess
import sys
import unittest

if __package__:
    from .resource_bench import cpu_seconds, measure, parse_ps, summarize
else:  # Changed test files CI invokes this file directly.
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
