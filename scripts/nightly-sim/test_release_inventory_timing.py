#!/usr/bin/env python3
"""Timing joins are advisory, conservative, and never sum concurrent steps."""
import unittest
from release_inventory import attach_timing, inventory, report, NIGHTLY


def make_job(name, steps, **extra):
    return {"name": name, "steps": [{"name": s, "run": "true"} for s in steps], **extra}


class TimingTests(unittest.TestCase):
    def test_rank_unreviewed_and_avoidable_steps(self):
        rows = inventory(NIGHTLY, {"jobs": {"j": make_job("Job", ["Sign", "Fetch", "Plan"])}})
        ledger = {rows[0]["key"]: {"fingerprint": rows[0]["fingerprint"],
                                   "classification": "irreducible", "reason": "sign"}}
        result = report(rows, ledger)
        attach_timing(result, {"jobs": {"Job": {"steps": {"Sign": 900, "Fetch": 600, "Plan": 3}}}})
        self.assertEqual(result["timing"]["review_priority"], [rows[1]["key"], rows[2]["key"]])
        self.assertEqual(result["timing"]["coverage"], {"historical_name_match": 3})
        self.assertEqual(result["operations"][0]["historical_median_seconds"], 900)
        self.assertEqual(result["operations"][1]["status"], "unreviewed")

    def test_refuse_ambiguous_and_matrix_names(self):
        jobs = {"a": make_job("Same", ["A"]), "b": make_job("Same", ["A"]),
                "c": make_job("Unique", ["Repeat", "Repeat", "Other"]),
                "d": make_job("Leg", ["A"], strategy={"matrix": {"arch": ["arm64"]}}),
                "e": make_job("Dynamic ${{ matrix.arch }}", ["A"]),
                "f": make_job("Normalized (suffix)", ["A"])}
        rows = inventory(NIGHTLY, {"jobs": jobs}, {"a", "c", "d", "e", "f"})
        result = report(rows, {})
        attach_timing(result, {"jobs": {"Same": {"steps": {"A": 20}},
                                        "Unique": {"steps": {"Repeat": 4, "Other": 0}}}})
        self.assertEqual(result["timing"]["coverage"], {"ambiguous_or_opaque": 6, "historical_name_match": 1})
        self.assertEqual(len(result["timing"]["review_priority"]), 1)
        self.assertEqual(result["timing"]["review_priority"][0], rows[3]["key"])

    def test_normalized_job_collision_in_unselected_job(self):
        definition = {"jobs": {"j": make_job("Job", ["A"]),
                               "matrix": make_job("Job (${{ matrix.arch }})", ["A"])}}
        result = report(inventory(NIGHTLY, definition, {"j"}), {})
        attach_timing(result, {"jobs": {"Job": {"steps": {"A": 20}}}})
        self.assertEqual(result["timing"]["coverage"], {"ambiguous_or_opaque": 1})

    def test_missing_history_and_other_workflow(self):
        definition = {"jobs": {"j": make_job("Job", ["A"])}}
        rows = inventory(NIGHTLY, definition) + inventory(".github/workflows/rc.yml", definition)
        result = report(rows, {})
        attach_timing(result, {"jobs": {}})
        self.assertEqual(result["timing"]["coverage"], {"different_workflow": 1, "missing_history": 1})
        self.assertEqual(result["timing"]["review_priority"], [])

    def test_reject_invalid_durations(self):
        rows = inventory(NIGHTLY, {"jobs": {"j": make_job("Job", ["A"])}})
        for invalid in (-1, True, float("nan"), float("inf"), "4"):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                attach_timing(report(rows, {}), {"jobs": {"Job": {"steps": {"A": invalid}}}})


if __name__ == "__main__":
    unittest.main()
