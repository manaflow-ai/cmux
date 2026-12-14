# SPDX-License-Identifier: MIT
import unittest

from .trialplan import design_fields, make_schedule, manifest


class TrialPlanTests(unittest.TestCase):
    def setUp(self):
        self.tasks = [{"id": "editor"}, {"id": "counter"}]
        self.arms = ["a", "b", "c"]

    def test_identity_binds_seed_and_order(self):
        fields = design_fields(self.tasks, self.arms, 1)
        self.assertEqual(fields, {"seed": 1, "task_order": ["editor", "counter"],
                                  "arm_order": ["a", "b", "c"]})
        self.assertNotEqual(fields, design_fields(self.tasks, self.arms, 2))
        self.assertNotEqual(fields, design_fields(self.tasks[::-1], self.arms, 1))
        self.assertNotEqual(fields, design_fields(self.tasks, self.arms[::-1], 1))

    def test_schedule_reproducible_and_complete(self):
        schedule = make_schedule(self.tasks, self.arms, 5, 1)
        self.assertEqual(schedule, make_schedule(self.tasks, self.arms, 5, 1))
        self.assertNotEqual(schedule, make_schedule(self.tasks, self.arms, 5, 2))
        self.assertEqual(len(schedule), 30)
        self.assertEqual(len({(i, t["id"], a) for i, t, a in schedule}), 30)
        self.assertEqual(self.arms, ["a", "b", "c"])

    def test_manifest_names_every_expected_attempt(self):
        schedule = make_schedule(self.tasks, self.arms, 2, 3)
        design = dict(design_fields(self.tasks, self.arms, 3), digest="fixture")
        result = manifest("run1", design, "linux", schedule)
        self.assertEqual(result["run_id"], "run1")
        self.assertEqual(result["design"], design)
        self.assertEqual(result["platform"], "linux")
        self.assertEqual(result["planned"], [
            {"trial": i, "task": t["id"], "arm": a} for i, t, a in schedule])
