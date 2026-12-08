#!/usr/bin/env python3
"""scripts/ci/fast_gate_static_checks.py's Localization parity guard compares every finding, not the checker's sample.

cmux#77376: localization_catalog.py prints 40 diagnostics by default. The guard compared the base's 40 with the merge's
40; a change that lowered other catalogs' counts moved the sample, and findings it never touched read as its own (32
"added" needs_review lines of an untouched catalog while the change cut the findings from 36100 to 8919).
"""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("fgsc_parity", ROOT / "scripts/ci/fast_gate_static_checks.py")
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)


class ParitySample(unittest.TestCase):
    def test_localization_parity_prints_every_finding(self):
        argv = next(argv for name, argv, _ in mod.GUARDS if name == "Localization parity")
        self.assertIn("--limit", argv)
        self.assertEqual(argv[argv.index("--limit") + 1], "0")

    def test_a_moved_sample_adds_nothing_once_both_sides_print_all(self):
        # Every finding printed on both sides: the merge's lines are a subset of the base's, so nothing is added.
        base = "".join(f"A.xcstrings:k{i}:de: : state is 'needs_review'\n" for i in range(60))
        merge = "".join(f"A.xcstrings:k{i}:de: : state is 'needs_review'\n" for i in range(20, 60))
        self.assertEqual(mod.added_findings(merge, base), [])


if __name__ == "__main__":
    unittest.main()
