# SPDX-License-Identifier: MIT
import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path

if __package__:
    from .concurrency_compare import COUNTS, compare, main, matrix
else:  # Changed test files CI invokes this file directly.
    from concurrency_compare import COUNTS, compare, main, matrix


def receipt(revision="base", factor=1):
    return [{"revision": revision, "platform": "fixture-platform",
             "workload": "owned_fixture_full_tree", "sessions": count, "rounds": 3,
             "summary": {"untrusted": True},
             "observations": [{"round": index, "wall_ms": 20 * factor,
                               "samples": [{"session": session, "ok": True, "ms": 10 * factor}
                                           for session in range(count)]}
                              for index in range(3)]} for count in COUNTS]


class ComparisonTests(unittest.TestCase):
    def test_full_matrix_recomputes_ratios_from_raw_samples(self):
        result = compare(receipt(), receipt("candidate", 0.5))
        self.assertTrue(result["comparable"])
        self.assertEqual(len(result["cells"]), 6)
        for cell in result["cells"]:
            self.assertEqual(cell["steady_throughput_ratio"], 2)
            self.assertEqual(cell["steady_p95_ratio"], 0.5)
            self.assertEqual(cell["base"]["steady"]["attempted"], 2 * cell["sessions"])

    def test_missing_and_duplicate_cells_fail(self):
        rows = receipt()
        for broken in (rows[:-1], rows + rows[:1]):
            with self.assertRaises(ValueError):
                matrix(broken)

    def test_missing_round_and_duplicate_session_fail(self):
        rows = receipt()
        rows[-1]["observations"].pop()
        with self.assertRaises(ValueError):
            matrix(rows)
        rows = receipt()
        rows[-1]["observations"][1]["samples"][1]["session"] = 0
        with self.assertRaises(ValueError):
            matrix(rows)

    def test_incomparable_or_mixed_identity_fails(self):
        candidate = receipt("candidate")
        for row in candidate:
            row["platform"] = "other-platform"
        with self.assertRaises(ValueError):
            compare(receipt(), candidate)
        candidate[0]["revision"] = "another-revision"
        with self.assertRaises(ValueError):
            matrix(candidate)

    def test_failures_suppress_ratios_and_keep_denominator(self):
        rows = receipt("candidate")
        rows[-1]["observations"][1]["samples"][0] = {"session": 0, "ok": False, "error": "TimeoutError"}
        result = compare(receipt(), rows)
        self.assertFalse(result["comparable"])
        cell = result["cells"][-1]
        self.assertFalse(cell["comparable"])
        self.assertEqual(cell["candidate"]["steady"]["failed"], 1)
        self.assertEqual(cell["candidate"]["steady"]["attempted"], 64)
        self.assertNotIn("steady_throughput_ratio", cell)

    def test_setup_failure_is_visible(self):
        rows = receipt("candidate")
        del rows[-1]["observations"]
        rows[-1]["setup_error"] = "RuntimeError"
        cell = compare(receipt(), rows)["cells"][-1]
        self.assertTrue(cell["candidate"]["setup_failed"])
        self.assertFalse(cell["comparable"])

    def test_invalid_latency_rejected(self):
        for value in (float("nan"), float("inf"), -1, True, 21):
            rows = receipt()
            rows[0]["observations"][0]["samples"][0]["ms"] = value
            with self.assertRaises(ValueError):
                matrix(rows)

    def test_cli_receipt_and_failure_exit(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp) / "base.jsonl"
            candidate = Path(tmp) / "candidate.jsonl"
            base.write_text("\n".join(map(json.dumps, receipt())))
            rows = receipt("candidate", 0.5)
            rows[0]["observations"][0]["samples"][0] = {"session": 0, "ok": False, "error": "TimeoutError"}
            candidate.write_text("\n".join(map(json.dumps, rows)))
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                code = main([str(base), str(candidate), "--same-run-conditions"])
            self.assertEqual(code, 1)
            self.assertFalse(json.loads(output.getvalue())["comparable"])


if __name__ == "__main__":
    unittest.main()
