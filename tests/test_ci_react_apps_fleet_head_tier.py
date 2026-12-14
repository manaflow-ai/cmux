#!/usr/bin/env python3
"""react_apps_fleet.py --routed keeps today's fleet route until ci-web.yml passes CI_PR_HEAD_TIER.

cmux#76970 makes ci-web.yml pass ci.yml's head tier so the React check asks the PR router whether the fleet browser
step runs. ci-web.yml's overlay runs ci-stable's scripts/ci, so this script lands before that workflow edit: a run
with no head tier (absent or empty, every ci-web.yml before #76970) must route as it did, by the step table alone, not
send every pull request's React check to Actions.
"""
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import react_apps_fleet  # noqa: E402

ENV = {
    "GITHUB_EVENT_NAME": "pull_request",
    "CI_PR_BASE_REF": "feat-cmux-next",
    "CI_PR_HEAD_SHA": "5a4d4561b0daef7b9fd386c28cb058d348023d2d",
}
MATRIX = '[{"shard":1}]'
DIRECT = {"1": ["test/agent-pane-peer-chat.test.ts"]}


class HeadTierFallback(unittest.TestCase):
    def where(self, env: dict[str, str], table_route: bool | None) -> tuple[bool | None, str]:
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(react_apps_fleet, "diff_step_routed", return_value=table_route) as table:
            routed = react_apps_fleet.step_routed(ROOT)
        where, _ = react_apps_fleet.decide("sampled", MATRIX, DIRECT, env, routed)
        return table.called, where

    def test_no_head_tier_keeps_the_step_table_route(self):
        for name, extra in (("absent", {}), ("empty", {"CI_PR_HEAD_TIER": ""}), ("blank", {"CI_PR_HEAD_TIER": " "})):
            with self.subTest(head_tier=name):
                asked, where = self.where(ENV | extra, True)
                self.assertTrue(asked)
                self.assertEqual(where, "fleet")
                asked, where = self.where(ENV | extra, False)
                self.assertEqual(where, "actions")

    def test_a_head_below_the_full_tier_stays_on_actions(self):
        for tier in ("cheap", "none"):
            with self.subTest(tier=tier):
                asked, where = self.where(ENV | {"CI_PR_HEAD_TIER": tier}, True)
                self.assertFalse(asked)
                self.assertEqual(where, "actions")

    def test_full_tier_without_a_readable_event_is_unknown(self):
        asked, where = self.where(ENV | {"CI_PR_HEAD_TIER": "full"}, True)
        self.assertFalse(asked)
        self.assertEqual(where, "actions")


if __name__ == "__main__":
    unittest.main()
