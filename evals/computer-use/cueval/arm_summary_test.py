# SPDX-License-Identifier: MIT
"""Synthetic evaluation rows for separated arm and run timing reports."""
import unittest

if __package__:
    from .arm_summary import task_tables
else:
    from arm_summary import task_tables


def row(run="r1", arm="browser", task="handoff", wall=10, **extra):
    return {"run_id": run, "arm": arm, "task": task, "wall_s": wall,
            "success": True, "steps": 4, "turns": 3,
            "input_tokens": 100, "output_tokens": 20, **extra}


def task_rows(lines, task="handoff"):
    return [line.split() for line in lines if line.split() and line.split()[0] == task]


class ArmSummaryTests(unittest.TestCase):
    def test_separates_arms_and_runs(self):
        lines = task_tables([row(wall=10), row(wall=14), row(arm="native", wall=40),
                             row(run="r2", wall=90)])
        self.assertEqual([r[2] for r in task_rows(lines)], ["12.0", "40.0", "90.0"])
        self.assertEqual(sum(line.startswith("Run ") for line in lines), 3)

    def test_missing_tokens_remain_unknown(self):
        lines = task_tables([row(input_tokens=None), row(output_tokens=None), row(input_tokens=0, output_tokens=0)])
        result = task_rows(lines)[0]
        self.assertEqual(result[8:10], ["0", "1/3"])
        self.assertEqual(result[-1], "-")
        result = task_rows(task_tables([row(output_tokens=None)]))[0]
        self.assertEqual(result[8:10], ["-", "0/1"])

    def test_failed_attempts_remain_in_denominator_and_timing(self):
        result = task_rows(task_tables([row(wall=10), row(wall=30, success=False)]))[0]
        self.assertEqual(result[1:3], ["1/2", "20.0"])

    def test_task_named_all_is_distinct_from_total(self):
        lines = task_tables([row(task="ALL"), row(task="handoff")])
        self.assertEqual(len(task_rows(lines, "ALL")), 1)
        self.assertEqual(sum(line.startswith("[arm total]") for line in lines), 1)

    def test_turn_count_provenance_is_visible(self):
        lines = task_tables([row(meta={"turn_count_kind": "steps_or_messages_proxy"}), row(meta={})])
        header = next(line for line in lines if line.startswith("Run "))
        self.assertIn("steps_or_messages_proxy", header)
        self.assertIn("legacy/unspecified", header)

    def test_empty(self):
        self.assertEqual(task_tables([]), [])


if __name__ == "__main__":
    unittest.main()
