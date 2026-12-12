#!/usr/bin/env python3
"""A same-head reuse verdict reads check runs only when all statuses are green."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import head_tier  # noqa: E402


EVENT = {"pull_request": {"head": {"sha": "a" * 40}, "updated_at": "2026-12-11T00:01:00Z"}}


def status(context, state="success"):
    return {"context": context, "state": state}


def check(conclusion="success"):
    return {"id": 1, "name": "guard", "started_at": "2026-12-11T00:00:00Z",
            "status": "completed", "conclusion": conclusion}


class SameHeadStatusGate(unittest.TestCase):
    def test_missing_cutoff_reads_neither_api(self):
        with patch.object(head_tier, "statuses_at") as statuses, \
             patch.object(head_tier, "checks_at") as checks:
            self.assertEqual(head_tier.same_head_facts({}), {"same_head_landed": False})
            statuses.assert_not_called()
            checks.assert_not_called()

    def test_statuses_that_cannot_prove_land_never_read_checks(self):
        land = status(head_tier.LAND_STATUS)
        for rows in (None, [], {}, [None], [status("other")],
                     [status(head_tier.LAND_STATUS, "pending")],
                     [status(head_tier.LAND_STATUS, "failure"), land],
                     [land, status("other", "pending")], [land, status("other", "error")],
                     [land, status("other", "failure")], [land, {}], [land, None]):
            with self.subTest(rows=rows), \
                 patch.object(head_tier, "statuses_at", return_value=rows) as statuses, \
                 patch.object(head_tier, "checks_at") as checks:
                self.assertEqual(head_tier.same_head_facts(EVENT), {"same_head_landed": False})
                statuses.assert_called_once()
                checks.assert_not_called()

    def test_green_statuses_still_require_complete_green_checks(self):
        land = status(head_tier.LAND_STATUS)
        for statuses in ([land], [land, status("other")],
                         [land, status(head_tier.LAND_STATUS, "pending")]):
            for rows, expected in ((None, False), ([], False), ([check("failure")], False),
                                   ([check("skipped")], False), ([check()], True),
                                   ([check("neutral")], True)):
                with self.subTest(statuses=statuses, rows=rows), \
                     patch.object(head_tier, "statuses_at", return_value=statuses), \
                     patch.object(head_tier, "checks_at", return_value=rows) as checks:
                    self.assertEqual(head_tier.same_head_facts(EVENT), {"same_head_landed": expected})
                    checks.assert_called_once()


if __name__ == "__main__":
    unittest.main()
