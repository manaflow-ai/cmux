# SPDX-License-Identifier: MIT
import threading
import unittest
from types import SimpleNamespace

if __package__:
    from .concurrent_bench import COUNTS, check_tree, fixtures, measure, summarize
else:  # Changed test files CI invokes this file directly.
    from concurrent_bench import COUNTS, check_tree, fixtures, measure, summarize


class Client:
    def __init__(self, window, marker, barrier=None, fail=False):
        self.window, self.marker, self.barrier, self.fail = window, marker, barrier, fail

    def call(self, name, arguments, timeout):
        if self.barrier:
            self.barrier.wait(timeout=timeout)
        assert name == "get_ui_tree" and arguments["window_id"] == self.window
        if self.fail:
            raise TimeoutError()
        return SimpleNamespace(is_error=False, data={"window_id": self.window, "truncated": False,
                                                    "root": {"name": self.marker}})


class ConcurrentBenchTests(unittest.TestCase):
    def test_matrix_completes_concurrently(self):
        for n in COUNTS:
            gate = threading.Barrier(n)
            bindings = [(Client(str(i), f"marker-{i}", gate), str(i), f"marker-{i}") for i in range(n)]
            rows = measure(bindings, "", {m for _, _, m in bindings}, 3, 5)
            summary = summarize(rows)
            self.assertEqual(summary["first_round"]["completed"], n)
            self.assertEqual(summary["steady"]["completed"], 2 * n)
            self.assertEqual(summary["steady"]["failed"], 0)

    def test_failure_remains_in_denominator(self):
        bindings = [(Client("1", "a"), "1", "a"), (Client("2", "b", fail=True), "2", "b")]
        result = summarize(measure(bindings, "", {"a", "b"}, 2, 5))["steady"]
        self.assertEqual((result["attempted"], result["completed"], result["failed"]), (2, 1, 1))

    def test_cross_window_or_incomplete_results_are_rejected(self):
        for data in ({"window_id": "wrong", "truncated": False, "root": {"name": "a"}},
                     {"window_id": "1", "truncated": True, "root": {"name": "a"}},
                     {"window_id": "1", "truncated": False, "root": {"name": "b"}},
                     {"window_id": "1", "truncated": False,
                      "root": {"name": "a", "children": [{"name": "b"}]}}):
            with self.assertRaises(ValueError):
                check_tree(data, "1", "a", {"a", "b"})

    def test_duplicate_targets_are_rejected_before_execution(self):
        client = Client("1", "a")
        with self.assertRaises(ValueError):
            measure([(client, "1", "a"), (client, "2", "b")], "", {"a", "b"}, 2, 5)
        with self.assertRaises(ValueError):
            fixtures({"app_id": "fixture", "windows": [{"title": "same", "marker": "a"},
                                                               {"title": "same", "marker": "b"}]})


if __name__ == "__main__":
    unittest.main()
