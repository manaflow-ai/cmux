#!/usr/bin/env python3
"""base_red_land_tier.tier reads a landed head's land tier from its check runs, with no GitHub read."""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("brlt", ROOT / "scripts/measure/base_red_land_tier.py")
brlt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(brlt)


def pr(suites):
    return {"commits": {"nodes": [{"commit": {"checkSuites": {"nodes": suites}}}]}}


def suite(linux=(), router=()):
    return {"l": {"nodes": list(linux)}, "r": {"nodes": [{"conclusion": c} for c in router]}}


class Tier(unittest.TestCase):
    def test_linux_ran_is_full_with_minutes(self):
        run = {"conclusion": "SUCCESS", "startedAt": "2026-11-25T07:02:12Z", "completedAt": "2026-11-25T07:20:56Z"}
        got, mins = brlt.tier(pr([suite(router=["SUCCESS"]), suite(linux=[run])]))
        self.assertEqual(got, "full")
        self.assertAlmostEqual(mins, 18.73, places=1)

    def test_router_passed_without_linux_is_affected(self):
        # #64365's head (11-28): pr router green, `pr pipeline / linux` skipped.
        skipped = {"conclusion": "SKIPPED", "startedAt": None, "completedAt": None}
        self.assertEqual(brlt.tier(pr([suite(linux=[skipped], router=["CANCELLED", "SUCCESS"])])), ("affected", None))

    def test_no_router_verdict_or_null_suites_is_unknown(self):
        self.assertEqual(brlt.tier(pr([suite(router=["CANCELLED"])])), ("unknown", None))
        # A GraphQL resource-limit error nulls the suites' lists; that reads as unknown, never affected.
        self.assertEqual(brlt.tier(pr([{"l": None, "r": None}, None])), ("unknown", None))
        self.assertEqual(brlt.tier({"commits": {"nodes": []}}), ("unknown", None))


if __name__ == "__main__":
    unittest.main()
