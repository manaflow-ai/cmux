#!/usr/bin/env python3
"""The scroll lane's kept counters: a name added to the list is kept beside the others and read by no row."""
from __future__ import annotations

import os, sys, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
import large_session_lane_scroll_frames as lane  # noqa: E402

BEFORE = ("rows_made", "rows_walked", "row_configures", "scroll_realizes", "row_maps", "row_patches", "row_invalidations",
          "ffi_calls", "list_reloads", "section_sets", "rebuilds", "layout_rows", "row_cache_rows", "row_frames",
          "row_views_made", "row_contents_made", "stuck_header_updates", "viewport_rows", "layout_rows_sent",
          "layout_rows_read", "layout_seeds", "main_ns", "mirror_ns")


class Counters(unittest.TestCase):
    def test_the_counters_kept_before_are_kept_in_their_order_and_the_row_map_ones_follow(self):
        self.assertEqual(lane.COUNTERS[:len(BEFORE)], BEFORE)
        self.assertEqual(lane.COUNTERS[len(BEFORE):], ("row_maps_unchanged", "row_flushes", "row_batch_runs", "snapshot_rows", "snapshot_rows_main"))

    def test_no_gated_number_is_one_of_the_added_counters(self):
        added = set(lane.COUNTERS[len(BEFORE):])
        self.assertFalse(added & set(lane.GATED))
        self.assertFalse({f"{name}_per_frame" for name in added} & set(lane.GATED))


if __name__ == "__main__":
    unittest.main()
