# SPDX-License-Identifier: MIT
import contextlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

if not __package__:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cueval.concurrency_repeat import COUNTS, load_pairs, main, summarize_pairs


def receipt(revision, factor=1):
    return [{"revision": revision, "platform": "owned-fixture", "workload": "owned_fixture_full_tree",
             "sessions": count, "rounds": 3, "summary": {"untrusted": True},
             "observations": [{"round": index, "wall_ms": 20 * factor,
                               "samples": [{"session": session, "ok": True, "ms": 10 * factor}
                                           for session in range(count)]}
                              for index in range(3)]} for count in COUNTS]


def pairs():
    return [(receipt("base"), receipt("candidate", factor)) for factor in (0.5, 1, 2)]


class RepeatedComparisonTests(unittest.TestCase):
    def test_paired_median_and_range_preserve_variability(self):
        report = summarize_pairs(pairs())
        self.assertTrue(report["comparable"])
        self.assertEqual(report["pair_count"], 3)
        for cell in report["cells"]:
            expected = {"median": 1, "min": 0.5, "max": 2,
                        "improved_pairs": 1, "tied_pairs": 1, "regressed_pairs": 1}
            self.assertEqual(cell["steady_throughput_ratio"], expected)
            self.assertEqual(cell["steady_p95_ratio"], expected)
        self.assertEqual(report["pairs"][0]["cells"][0]["steady_throughput_ratio"], 2)

    def test_one_failed_pair_suppresses_only_affected_cell(self):
        inputs = pairs()
        inputs[1][1][-1]["observations"][1]["samples"][0] = {
            "session": 0, "ok": False, "error": "TimeoutError"}
        report = summarize_pairs(inputs)
        self.assertFalse(report["comparable"])
        self.assertTrue(report["cells"][0]["comparable"])
        cell = report["cells"][-1]
        self.assertEqual(cell["failed_pairs"], [2])
        self.assertNotIn("steady_throughput_ratio", cell)
        self.assertEqual(report["pairs"][1]["cells"][-1]["candidate"]["steady"]["failed"], 1)

    def test_cleanup_failure_keeps_counts_and_suppresses_aggregate(self):
        inputs = pairs()
        inputs[0][1][0]["cleanup_error"] = "RuntimeError"
        report = summarize_pairs(inputs)
        self.assertFalse(report["comparable"])
        self.assertEqual(report["cells"][0]["failed_pairs"], [1])
        cell = report["pairs"][0]["cells"][0]
        self.assertEqual(cell["candidate"]["steady"]["completed"], 2)
        self.assertTrue(cell["candidate"]["cleanup_failed"])
        self.assertNotIn("steady_p95_ratio", cell)
        inputs[0][1][0]["cleanup_error"] = ""
        with self.assertRaises(ValueError):
            summarize_pairs(inputs)

    def test_mismatched_revisions_and_too_few_pairs_fail(self):
        with self.assertRaises(ValueError):
            summarize_pairs(pairs()[:2])
        inputs = pairs()
        for row in inputs[1][1]:
            row["revision"] = "different"
        with self.assertRaises(ValueError):
            summarize_pairs(inputs)

    def test_zero_baseline_latency_has_no_p95_ratio_summary(self):
        inputs = pairs()
        for observation in inputs[0][0][0]["observations"]:
            for sample in observation["samples"]:
                sample["ms"] = 0
        report = summarize_pairs(inputs)
        self.assertIsNone(report["cells"][0]["steady_p95_ratio"])
        self.assertIsNotNone(report["cells"][0]["steady_throughput_ratio"])

    def test_hard_links_do_not_count_as_independent_trials(self):
        with tempfile.TemporaryDirectory() as tmp:
            left, right, alias = (Path(tmp) / name for name in ("base", "head", "alias"))
            left.write_text("\n".join(map(json.dumps, receipt("base"))), encoding="utf-8")
            right.write_text("\n".join(map(json.dumps, receipt("candidate"))), encoding="utf-8")
            os.link(left, alias)
            with self.assertRaisesRegex(ValueError, "reused"):
                load_pairs([(left, alias)])
            other = Path(tmp) / "other"
            other.write_bytes(right.read_bytes())
            with self.assertRaisesRegex(ValueError, "reused"):
                load_pairs([(left, right), (alias, other)])

    def test_cli_receipts_and_reused_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            args = ["--same-run-conditions"]
            paths = []
            for index, (before, after) in enumerate(pairs()):
                left, right = Path(tmp) / f"base-{index}.jsonl", Path(tmp) / f"head-{index}.jsonl"
                left.write_text("\n".join(map(json.dumps, before)), encoding="utf-8")
                right.write_text("\n".join(map(json.dumps, after)), encoding="utf-8")
                args += ["--pair", str(left), str(right)]
                paths.append((left, right))
            with self.assertRaises(ValueError):
                load_pairs(paths + [paths[0]])
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(main(args), 0)
            self.assertEqual(json.loads(out.getvalue())["pair_count"], 3)
            rows = receipt("candidate")
            rows[-1]["observations"][1]["samples"][0] = {
                "session": 0, "ok": False, "error": "TimeoutError"}
            paths[0][1].write_text("\n".join(map(json.dumps, rows)), encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(main(args), 1)


if __name__ == "__main__":
    unittest.main()
