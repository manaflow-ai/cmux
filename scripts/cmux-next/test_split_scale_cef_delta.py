#!/usr/bin/env python3
"""split-scale-bench.py's per-round CEF delta keeps the detach and attach call times (detach_ms, attach_ms), so each
browser round in report.json says how much of its first frame went to page detaches and attaches (instant-splits)."""
import unittest

from test_split_scale_diag_arms import load


class CefDelta(unittest.TestCase):
    def test_keeps_detach_attach_ms_and_fence_join(self):
        bench = load()
        before = {"detaches": 1, "attaches": 1, "detach_ms": 10.0, "attach_ms": 2.0, "fence_join_ms": 0.5,
                  "clip_ms": 4.0, "geometry_posts": 3}
        after = {"detaches": 10, "attaches": 10, "detach_ms": 351.25, "attach_ms": 40.5, "fence_join_ms": 3.0,
                 "clip_ms": 9.0, "geometry_posts": 3}
        self.assertEqual(bench.cef_delta(before, after), {"detaches": 9, "attaches": 9, "detach_ms": 341.25,
                                                          "attach_ms": 38.5, "fence_join_ms": 2.5})

    def test_a_lost_read_is_left_out(self):
        self.assertEqual(load().cef_delta({}, {"detach_ms": 5.0}), {})


if __name__ == "__main__":
    unittest.main()
