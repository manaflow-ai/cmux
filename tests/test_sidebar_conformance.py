#!/usr/bin/env python3
"""The pure parts of scripts/cmux-next/sidebar_conformance.py: the summary of a lane result and the A/B pass lines."""

from __future__ import annotations

import os, sys, unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "cmux-next"))
import sidebar_conformance as sc  # noqa: E402


def lane(maps=1.0, diffs=0, fuzz_failed=0, expect=None):
    scenarios = {"title/rename_far": {"capability": "title", "changed": 1, "counts": {"row_maps": maps}, "check": {"diffs": diffs}}}
    if expect:
        scenarios["title/rename_far"]["expect_failed"] = expect
    result = {"scenarios": scenarios, "fuzz": {"steps": 10, "failed_steps": fuzz_failed, "failures": [{"diffs": 2}] * fuzz_failed},
              "perf": {"rename_far": {"changed": 1, "counts": {"row_maps": maps, "rows_made": maps}, "main_ms_per_change": 0.2}}}
    result["summary"] = sc.summary(result)
    return result


def report(**arms):
    return {"arms": {name: {"competitors": {"sidebar": data}} for name, data in arms.items()}}


class SidebarConformanceTests(unittest.TestCase):
    def test_a_clean_lane_is_conformant(self):
        s = lane()["summary"]
        self.assertTrue(s["conformant"])
        self.assertEqual(s["diff_total"], 0)
        self.assertEqual(s["capabilities_exercised"], ["title"])

    def test_a_diff_an_expectation_or_a_fuzz_step_fails_the_lane(self):
        self.assertFalse(lane(diffs=3)["summary"]["conformant"])
        self.assertFalse(lane(expect=["title is old"])["summary"]["conformant"])
        self.assertFalse(lane(fuzz_failed=1)["summary"]["conformant"])
        self.assertEqual(lane(diffs=3, fuzz_failed=1)["summary"]["diff_total"], 5)

    def test_a_refused_change_is_not_a_pass_of_its_capability(self):
        result = {"scenarios": {"color/set": {"capability": "color", "not_exercised": "unknown action", "check": {"diffs": 0}}}}
        s = sc.summary(result)
        self.assertEqual(s["not_exercised"], ["color/set"])
        self.assertIn("color", s["capabilities_never_exercised"])

    def test_rows_mapped_over_the_rows_changed_are_listed(self):
        self.assertEqual(lane(maps=40)["summary"]["rows_mapped_over_changed"][0]["row_maps"], 40)

    def lines(self, base, head):
        return {item["name"]: item["pass"] for item in sc.compare(base, head)["lines"]}

    def test_the_pass_lines_hold_for_equal_clean_runs(self):
        run = report(small=lane(), large=lane())
        lines = self.lines(run, run)
        self.assertTrue(all(lines.values()), lines)

    def test_head_diffs_fail_the_first_line_and_base_diffs_only_its_own(self):
        lines = self.lines(report(small=lane(diffs=1)), report(small=lane()))
        self.assertTrue(lines["zero conformance diffs on head"])
        self.assertFalse(lines["zero conformance diffs on base"])
        lines = self.lines(report(small=lane()), report(small=lane(diffs=1)))
        self.assertFalse(lines["zero conformance diffs on head"])

    def test_more_rows_mapped_than_changed_fails(self):
        lines = self.lines(report(small=lane()), report(small=lane(maps=30)))
        self.assertFalse(lines["rows mapped per change equals workspaces changed"])
        self.assertFalse(lines["no metric worse than base"])

    def test_work_that_grows_with_the_session_is_not_flat(self):
        lines = self.lines(report(small=lane(), large=lane()), report(small=lane(), large=lane(maps=900)))
        self.assertFalse(lines["counted work flat from small to large"])

    def test_nothing_measured_is_not_a_pass(self):
        lines = self.lines({}, {})
        self.assertTrue(all(value is None for value in lines.values()), lines)

    def test_the_table_names_every_capability_and_what_is_not_automated(self):
        text = sc.table()
        for item in sc.CAPABILITIES:
            self.assertIn(item[1], text)
        self.assertIn("type-to-find", text)


if __name__ == "__main__":
    unittest.main()
