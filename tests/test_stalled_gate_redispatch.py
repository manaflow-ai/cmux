#!/usr/bin/env python3
# test-category: regression why=cmux#79803's fast-gates dispatch sat queued 33 min and nothing alarmed
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "cmux-next"))
import stalled_gate_redispatch as s  # noqa: E402

NOW = 1_796_966_200.0  # 2026-12-11T05:16:40Z
OLD = "2026-12-11T04:34:15Z"  # 4+ hours before NOW? NOW is 05:16:40Z


class Stalled(unittest.TestCase):
    def test_old_queued_dispatch_is_stalled_and_young_is_not(self):
        old = {"workflow": "cmux-next-fast-gates.yml", "status": "queued", "event": "workflow_dispatch",
               "createdAt": OLD, "displayTitle": "cmux-next fast gates pr=79803", "id": 1}
        young = dict(old, createdAt="2026-12-11T05:15:00Z", id=2)
        got = s.stalled([old, young], NOW)
        self.assertEqual([(g["id"], g["input"], g["value"]) for g in got], [(1, "pr", "79803")])

    def test_started_or_other_events_are_left_alone(self):
        base = {"workflow": "cmux-next-fast-gates.yml", "createdAt": OLD, "displayTitle": "pr=1", "id": 1}
        self.assertEqual(s.stalled([dict(base, status="in_progress", event="workflow_dispatch")], NOW), [])
        self.assertEqual(s.stalled([dict(base, status="queued", event="pull_request")], NOW), [])


if __name__ == "__main__":
    unittest.main()
