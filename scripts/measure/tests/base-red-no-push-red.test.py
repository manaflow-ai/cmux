#!/usr/bin/env python3
"""base_red_no_push_red sorts NOW's "no push red" rows by what base-red-watch paged, with no GitHub read."""
from __future__ import annotations

import importlib.util
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("brnpr", ROOT / "scripts/measure/base_red_no_push_red.py")
brnpr = importlib.util.module_from_spec(spec)
sys.modules["brnpr"] = brnpr
spec.loader.exec_module(brnpr)

# first-parent history, newest first: f (fix) ... c (culprit) ... 9 (green)
SHAS = [c * 12 for c in "fedcba9"]
POSITION = {s: i for i, s in enumerate(SHAS)}
FIX, CULPRIT, GREEN = SHAS[0], SHAS[3], SHAS[6]


def page(ts: str, red: str, green: str, suspects: str) -> str:
    text = f"base red\n- `cmux-next post-merge batch / web / web-typecheck` red (first red at {red}, last green at " \
           f"{green}); suspects: {suspects}"
    return json.dumps({"ts": ts, "text": text})


def row(**kw) -> dict:
    base = {"sha": FIX, "date": "2026-11-30T10:00:00Z", "culprit": CULPRIT, "culprit_pr": 100, "pr": 200,
            "why": brnpr.WHY, "subject": "base red fix"}
    return {**base, **kw}


class Classify(unittest.TestCase):
    def cls(self, pages: list[str], r: dict | None = None):
        text = "\n".join(pages)
        raw = [json.loads(p)["text"] for p in pages]
        return brnpr.classify(r or row(), POSITION, brnpr.ranges(text), raw)

    def test_a_page_naming_the_culprit_hours_after_the_fix_is_late_wide(self):
        cls, g = self.cls([page("2026-11-30T15:00:00Z", SHAS[1], GREEN, "#100, #101")])
        self.assertEqual(cls, "late_wide")
        self.assertEqual(g["job"], "cmux-next post-merge batch / web / web-typecheck")

    def test_the_same_page_within_the_hour_is_claimed_in_time(self):
        self.assertEqual(self.cls([page("2026-11-30T10:30:00Z", SHAS[1], GREEN, "#100")])[0], "claimed_in_time")

    def test_a_range_that_holds_but_neither_names_nor_starts_at_the_culprit(self):
        self.assertEqual(self.cls([page("2026-11-30T09:00:00Z", SHAS[1], GREEN, "#101")])[0], "held_not_named")

    def test_no_range_holds_it(self):
        self.assertEqual(self.cls([page("2026-11-30T09:00:00Z", SHAS[1], SHAS[2], "#100")])[0], "no_range_mentioned")
        self.assertEqual(self.cls([page("2026-11-30T09:00:00Z", SHAS[1], SHAS[2], "#101")])[0], "no_range")

    def test_a_culprit_outside_the_history(self):
        self.assertEqual(self.cls([], row(culprit="0" * 12))[0], "not_in_history")


class Measure(unittest.TestCase):
    def test_counts_spans_and_fix_text_agreement(self):
        pages = page("2026-11-30T15:00:00Z", SHAS[1], GREEN, "#100")
        rows = [row(), row(why="the fix names no culprit")]
        out = brnpr.measure(rows, POSITION, {FIX: "base red fix: web-typecheck after #100"}, pages)
        self.assertEqual(out["rows"], 1)
        self.assertEqual(out["by_class"], {"late_wide": 1})
        self.assertEqual(out["median_span"], {"late_wide": 5})
        self.assertEqual(out["late_wide_fix_names_job"], 1)

    def test_job_words_take_the_bundled_test_stem(self):
        self.assertIn("next-docs", brnpr.job_words("cmux-next post-merge batch / web / Web tests › tests/next-docs.test.ts"))
        self.assertTrue(brnpr.fix_names_job("fix next-docs red", "a / web / Web tests › tests/next-docs.test.ts"))
        self.assertFalse(brnpr.fix_names_job("fix something else", "a / web / Web tests › tests/next-docs.test.ts"))


if __name__ == "__main__":
    unittest.main()
