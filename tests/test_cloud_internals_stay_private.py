#!/usr/bin/env python3
"""Cloud design internals moved to the private platform repo stay out of this one.

Leo: "this along side our cmux-vmd internals of pause-resume and our algorithms absolutely must be private."
"""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

PATHS = (
    "docs/internal/machine-router.md",
    "docs/cloud-startup-latency.md",
    "docs/cloud-startup-latency",
)


class CloudInternalsStayPrivate(unittest.TestCase):
    def test_moved_paths_are_gone(self) -> None:
        back = [p for p in PATHS if (ROOT / p).exists()]
        self.assertEqual(back, [], f"these live in the private platform repo now: {back}")


if __name__ == "__main__":
    unittest.main()
