#!/usr/bin/env python3
"""bench_tab_discard.py --expect-discard can pass: the app is opted in to discards, and its plain page has nothing
that keeps it loaded.

1. An unset `browser.hibernation` never discards a hidden page on its own, at any memory pressure (#25791,
   `BrowserHibernationSetting.discardsAutomatically`). The bench launched the app with it unset and expected every
   plain tab discarded under critical pressure, so `--expect-discard` failed on every build (`discarded_plain=0/1`,
   `PERF-TAB-DISCARD-VERDICT FAIL 1:plain_not_discarded,1:wake_url`). The run's cmux.json now sets
   `"hibernation": "moderate"` for --expect-discard, leaves it unset without it, and a `browser.hibernation` in
   --config still wins.
2. Opted in, the plain tab was still kept, as `form_input`. The bench's script call (its scroll) runs with a user
   gesture, so the page's busy recorder, attached late, counts the page as used and compares each field with its
   default (`BrowserPageBusy`: `changed`); the bench page's `<select>` had no default option, so its first option
   being selected read as the person's edit. Every field of bench_hibernation.PAGE now loads at its default.

    python3 tests/test_bench_tab_discard.py
"""
from __future__ import annotations

import sys
import unittest
from html.parser import HTMLParser
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/cmux-next/bench_tab_discard.py"
PAGES = ROOT / "scripts/cmux-next/bench_hibernation.py"
sys.path.insert(0, str(SCRIPT.parent))
import bench_hibernation  # noqa: E402  (macos_libs stands in for libproc off a Mac)
import bench_tab_discard as bench  # noqa: E402


class ExpectDiscardOptsIn(unittest.TestCase):
    def test_expect_discard_sets_hibernation(self):
        config = bench.app_config({}, expect_discard=True)
        self.assertEqual(config["browser"], {"keepNeighborTabsAwake": 0, "hibernation": "moderate"})

    def test_default_run_leaves_hibernation_unset(self):
        config = bench.app_config({}, expect_discard=False)
        self.assertEqual(config["browser"], {"keepNeighborTabsAwake": 0})

    def test_config_hibernation_wins(self):
        config = bench.app_config({"browser": {"hibernation": "aggressive", "freezeHiddenTabs": "off"}},
                                  expect_discard=True)
        self.assertEqual(config["browser"], {"keepNeighborTabsAwake": 0, "hibernation": "aggressive",
                                             "freezeHiddenTabs": "off"})

    def test_other_settings_merge_beside_the_opt_in(self):
        config = bench.app_config({"terminal": {"fontSize": 13}}, expect_discard=True)
        self.assertEqual(config["browser"]["hibernation"], "moderate")
        self.assertEqual(config["terminal"], {"fontSize": 13})


class _Fields(HTMLParser):
    """Each field as the page loads it, against the default the probe compares it with (`changed` in
    BrowserPageBusy's recorder and fieldProbeScript): a select whose selected option is not its default option,
    a checked box with no `checked` attribute, a field whose value is not its `value` attribute."""

    def __init__(self):
        super().__init__()
        self.selects: list[list[bool]] = []
        self.inside = False
        self.fields: list[tuple[str, dict]] = []

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        if tag == "select":
            self.selects.append([])
            self.inside = True
        elif tag == "option" and self.inside:
            self.selects[-1].append("selected" in attributes)
        elif tag in ("input", "textarea"):
            self.fields.append((tag, attributes))

    def handle_endtag(self, tag):
        if tag == "select":
            self.inside = False


class PlainPageLoadsAtDefaults(unittest.TestCase):
    def setUp(self):
        self.page = _Fields()
        self.page.feed(bench_hibernation.PAGE.format(n=0, article="", heap=0))

    def test_every_select_has_a_default_option(self):
        self.assertTrue(self.page.selects, "the bench page has its form")
        for options in self.page.selects:
            # With no option marked selected the browser selects the first, which is not its default: an edit.
            self.assertEqual(options.count(True), 1, f"select options {options}: mark exactly one default")

    def test_no_field_differs_from_its_default_at_load(self):
        # A text field or box with no value or checked attribute loads at its default; nothing on the page sets one.
        self.assertNotIn("defaultValue", bench_hibernation.PAGE)
        self.assertNotRegex(bench_hibernation.PAGE.split("<script>")[1], r"\.(value|checked)\s*=")


if __name__ == "__main__":
    unittest.main()
