# SPDX-License-Identifier: MIT
import sys
import unittest
from pathlib import Path

if not __package__:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cueval.concurrency_cost import COUNTS, compare_costs


def observations(revision):
    return [{"revision": revision, "platform": "fixture-platform", "workload": "owned_fixture_full_tree",
             "sessions": count, "rounds": 2,
             "observations": [{"round": index, "wall_ms": 20,
                               "samples": [{"session": s, "ok": True, "ms": 10}
                                           for s in range(count)]} for index in range(2)]}
            for count in COUNTS]


def resources(revision, factor=1):
    return [{"revision": revision, "sessions": count, "roles": ["worker", "helper"],
             "receipt": {"accounting_valid": True, "benchmark_exit_code": 0, "timed_out": False,
                         "sample_errors": [], "sampling_interval_seconds": 0.25,
                         "metrics": {"elapsed_seconds": 1, "cpu_seconds": factor * count / 10,
                                     "peak_sampled_sum_rss_bytes": factor * 1000,
                                     "processes": [{"pid": 123, "cpu_seconds": factor * count / 20,
                                                    "peak_sampled_rss_bytes": factor * 800},
                                                   {"pid": 456, "cpu_seconds": factor * count / 20,
                                                    "peak_sampled_rss_bytes": factor * 400}]}}}
            for count in COUNTS]


class ResourceComparisonTests(unittest.TestCase):
    def compare(self, before=None, after=None, base=None, head=None):
        return compare_costs(base if base is not None else observations("base"),
                             head if head is not None else observations("head"),
                             before if before is not None else resources("base"),
                             after if after is not None else resources("head", 0.5))

    def test_costs_use_all_completed_calls_and_simultaneous_rss(self):
        result = self.compare()
        self.assertTrue(result["comparable"])
        for cell in result["cells"]:
            self.assertEqual(cell["base"]["completed"], cell["sessions"] * 2)
            self.assertEqual(cell["observations"]["base"]["steady"]["p95_ms"], 10)
            self.assertEqual(cell["observations"]["candidate"]["steady"]["operations_per_second"],
                             cell["sessions"] / 0.02)
            self.assertAlmostEqual(cell["base"]["cpu_ms_per_completed_observation"], 50)
            self.assertEqual(cell["base"]["peak_sampled_sum_rss_bytes"], 1000)
            self.assertAlmostEqual(cell["cpu_ms_per_completed_observation_ratio"], 0.5)
            self.assertEqual(cell["peak_sampled_sum_rss_bytes_ratio"], 0.5)

    def test_missing_duplicate_and_mislabeled_resources(self):
        for rows in (resources("base")[:-1], resources("base") + resources("base")[:1],
                     resources("other")):
            with self.subTest(rows=len(rows)), self.assertRaises(ValueError):
                self.compare(before=rows)

    def test_roles_and_sampling_interval_must_match(self):
        rows = resources("head")
        rows[0]["roles"] = ["worker", "different"]
        with self.assertRaises(ValueError):
            self.compare(after=rows)
        rows = resources("head")
        rows[0]["receipt"]["sampling_interval_seconds"] = 0.5
        with self.assertRaises(ValueError):
            self.compare(after=rows)

    def test_failures_do_not_produce_ratios(self):
        rows = resources("head")
        rows[0]["receipt"].update(accounting_valid=False, metrics=None)
        head = observations("head")
        head[1]["observations"][1]["samples"][0] = {
            "session": 0, "ok": False, "error": "TimeoutError"}
        head[2]["cleanup_error"] = "RuntimeError"
        result = self.compare(after=rows, head=head)
        self.assertFalse(result["comparable"])
        for cell in result["cells"][:3]:
            self.assertFalse(cell["comparable"])
            self.assertNotIn("cpu_ms_per_completed_observation_ratio", cell)
        self.assertTrue(result["cells"][3]["comparable"])

    def test_invalid_resource_totals_and_time_fail(self):
        for field, value in (("cpu_seconds", float("nan")), ("cpu_seconds", 99),
                             ("peak_sampled_sum_rss_bytes", 1), ("elapsed_seconds", 0.01)):
            rows = resources("head")
            rows[0]["receipt"]["metrics"][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.compare(after=rows)

    def test_zero_baseline_cpu_is_undefined_ratio(self):
        rows = resources("base")
        rows[0]["receipt"]["metrics"]["cpu_seconds"] = 0
        for process in rows[0]["receipt"]["metrics"]["processes"]:
            process["cpu_seconds"] = 0
        report = self.compare(before=rows)
        self.assertIsNone(report["cells"][0]["cpu_ms_per_completed_observation_ratio"])


if __name__ == "__main__":
    unittest.main()
