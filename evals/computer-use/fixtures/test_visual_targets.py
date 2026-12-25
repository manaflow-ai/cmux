# SPDX-License-Identifier: MIT
"""Pure fixture layout and receipt tests; no desktop or Tk required."""

import itertools
import unittest

if __package__:
    from .visual_targets import hit, layout, receipt
else:
    from visual_targets import hit, layout, receipt


class VisualTargetsTest(unittest.TestCase):
    def test_seeded_layouts_are_reproducible_and_distinct(self):
        a = layout(17, 481, 361)
        self.assertEqual(a, layout(17, 481, 361))
        self.assertNotEqual(a, layout(18, 481, 361))
        self.assertEqual(sorted(a), [f"T{i:02d}" for i in range(1, 13)])

    def test_randomized_targets_are_disjoint_and_in_bounds(self):
        for seed in range(64):
            for width, height in ((320, 240), (481, 361), (1001, 751)):
                targets = layout(seed, width, height)
                self.assertEqual(len(targets), 12)
                self.assertEqual(sorted(w for _, _, w, _ in targets.values()), sorted((12, 20, 32, 48) * 3))
                for name, (x, y, w, h) in targets.items():
                    self.assertGreaterEqual(x, 0)
                    self.assertGreaterEqual(y, 0)
                    self.assertLessEqual(x + w, width)
                    self.assertLessEqual(y + h, height)
                    self.assertEqual(hit(targets, x + w / 2, y + h / 2), name)
                for a, b in itertools.combinations(targets.values(), 2):
                    ax, ay, aw, ah = a
                    bx, by, bw, bh = b
                    self.assertTrue(ax + aw <= bx or bx + bw <= ax or ay + ah <= by or by + bh <= ay)

    def test_hit_edges_and_misses(self):
        targets = {"A": (10, 20, 12, 8), "B": (30, 20, 12, 8)}
        for x, y in ((10, 20), (21.999, 27.999), (10, 27.999)):
            self.assertEqual(hit(targets, x, y), "A")
        for x, y in ((9.999, 20), (10, 19.999), (22, 20), (10, 28), (-1, -1)):
            self.assertIsNone(hit(targets, x, y))
        self.assertEqual(hit(targets, 30, 20), "B")

    def test_receipts_include_generation_and_misses(self):
        targets = {"A": (10, 20, 12, 8)}
        self.assertEqual(receipt(targets, 7, 16, 24),
                         {"generation": 7, "x": 16, "y": 24, "target": "A"})
        self.assertEqual(receipt(targets, 8, 22, 24),
                         {"generation": 8, "x": 22, "y": 24, "target": None})

    def test_invalid_dimensions(self):
        for w, h in ((319, 240), (320, 239), (0, 0)):
            with self.assertRaises(ValueError):
                layout(1, w, h)


if __name__ == "__main__":
    unittest.main()
