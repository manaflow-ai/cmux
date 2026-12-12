#!/usr/bin/env python3
"""The router's tier and handoff decisions share one ancestry walk for the exact event."""
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pr_router as router


class LandUpdateFacts(unittest.TestCase):
    def setUp(self):
        self.event = {
            "action": "synchronize",
            "pull_request": {"labels": [{"name": router.head_tier.LAND_LABEL}]},
        }
        self.callees = {"machine-channel.yml": {"land_handoff_only": True}}

    def test_known_positive_and_negative_facts_need_no_second_walk(self):
        for base_merge, by_github, expected in (
            (True, True, True), (True, False, False),
            (False, True, False), (False, False, False),
        ):
            with self.subTest(base_merge=base_merge, by_github=by_github), \
                 patch.object(router.head_tier, "head_facts") as walk:
                facts = {"base_merge_only": base_merge, "by_github": by_github,
                         "previous_green": True}
                self.assertEqual(router.land_update_head(self.event, self.callees, facts), expected)
                walk.assert_not_called()

    def test_partial_or_absent_facts_preserve_existing_reader(self):
        for facts in (None, {}, {"same_patch_green": True}, {"base_merge_only": True}):
            with self.subTest(facts=facts), patch.object(
                router.head_tier, "head_facts",
                return_value={"base_merge_only": True, "by_github": True},
            ) as walk:
                self.assertTrue(router.land_update_head(self.event, self.callees, facts))
                walk.assert_called_once_with(self.event)
        with patch.object(router.head_tier, "head_facts", return_value=None):
            self.assertFalse(router.land_update_head(self.event, self.callees))

    def test_other_events_or_no_handoff_callee_never_read_ancestry(self):
        with patch.object(router.head_tier, "head_facts") as walk:
            self.assertFalse(router.land_update_head(
                {**self.event, "action": "labeled"}, self.callees))
            self.assertFalse(router.land_update_head(self.event, {}))
            self.assertFalse(router.land_update_head(
                {"action": "synchronize", "pull_request": {"labels": []}}, self.callees))
            walk.assert_not_called()


if __name__ == "__main__":
    unittest.main()
