#!/usr/bin/env python3
"""scripts/measure/post_merge_kway_bisect.py: bisect chains from probe runs, rounds at k ways, and the replay."""

from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
_spec = importlib.util.spec_from_file_location("post_merge_kway_bisect", ROOT / "scripts/measure/post_merge_kway_bisect.py")
kway = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(kway)


def probe(run_id: int, sha: str, start: str, end: str, conclusion: str = "failure", confirm: bool = False) -> dict:
    title = f"probe web web-tests at {sha}" + (" confirm red-1" if confirm else "")
    return {"id": run_id, "display_title": title, "status": "completed", "conclusion": conclusion,
            "created_at": start, "run_started_at": start, "updated_at": end}


class KWayMeasureTest(unittest.TestCase):
    def test_rounds_shrink_with_ways(self) -> None:
        self.assertEqual([kway.bisect_rounds(138, k) for k in (2, 3, 4, 8)], [8, 5, 4, 3])
        self.assertEqual(kway.bisect_rounds(1, 3), 0)

    def test_title_parse(self) -> None:
        self.assertEqual(kway.parse_title("probe web web-tests at abc confirm red-1"), ("web", "web-tests", "abc", True))
        self.assertIsNone(kway.parse_title("batch tick"))

    def test_a_chain_ends_at_its_confirm_run(self) -> None:
        runs = [probe(1, "s9", "2026-12-01T10:00:00Z", "2026-12-01T10:10:00Z"),
                probe(2, "s0", "2026-12-01T10:12:00Z", "2026-12-01T10:22:00Z", "success"),
                probe(3, "s5", "2026-12-01T10:24:00Z", "2026-12-01T10:34:00Z"),
                probe(4, "s5", "2026-12-01T10:36:00Z", "2026-12-01T10:46:00Z", confirm=True)]
        chains = kway.chains(runs)
        self.assertEqual([[r["id"] for r in c] for c in chains], [[1, 2, 3]])

    def test_replay_prices_more_probes_for_fewer_rounds(self) -> None:
        first_parent = [f"s{i}" for i in range(16, -1, -1)]  # newest first
        runs = [probe(1, "s16", "2026-12-01T10:00:00Z", "2026-12-01T10:10:00Z"),
                probe(2, "s0", "2026-12-01T10:12:00Z", "2026-12-01T10:22:00Z", "success"),
                probe(3, "s8", "2026-12-01T10:24:00Z", "2026-12-01T10:34:00Z")]
        out = kway.replay(runs, first_parent, [2, 4])
        row = out["rows"][0]
        self.assertEqual(row["range"], 16)
        self.assertEqual((row["k2"]["rounds"], row["k4"]["rounds"]), (6, 4))
        self.assertEqual((row["k2"]["probes"], row["k4"]["probes"]), (6, 8))
        self.assertLess(row["k4"]["wall_hours"], row["k2"]["wall_hours"])


if __name__ == "__main__":
    unittest.main()
