#!/usr/bin/env python3
"""fast_gate_static_checks.added_findings: a tally whose total grows with the files a pull request adds is no finding.

check-tracked-paths-mapped.py prints "N of M tracked paths fall back to a default"; M counts every tracked file, so
cmux#82674, which added five files and no unmapped path, failed static checks on that line alone (2026-12-13).
"""
from __future__ import annotations

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fast_gate_static_checks as mod  # noqa: E402

TAIL = " tracked paths fall back to a default in docs/benches/relevance-map.toml: run scripts/bench/cmux-bench"


class TallyIsNoFinding(unittest.TestCase):
    def test_tracked_path_total_growing_adds_nothing(self):
        base = "unmapped: a/x.json\n1 of 100" + TAIL
        merge = "unmapped: a/x.json\n1 of 105" + TAIL
        self.assertEqual(mod.added_findings(merge, base), [])

    def test_new_unmapped_path_is_still_a_finding(self):
        base = "unmapped: a/x.json\n1 of 100" + TAIL
        merge = "unmapped: a/x.json\nunmapped: b/y.json\n2 of 101" + TAIL
        self.assertEqual(mod.added_findings(merge, base), ["unmapped: b/y.json"])


if __name__ == "__main__":
    unittest.main()
