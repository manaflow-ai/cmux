#!/usr/bin/env python3
"""scripts/ci/previous_stable_dmgs.py picks the delta bases of a stable release: older stable tags only."""
import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("previous_stable_dmgs", ROOT / "scripts/ci/previous_stable_dmgs.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

RELEASES = [
    {"tagName": "v0.65.2.2"}, {"tagName": "v0.65.2.1"}, {"tagName": "v0.65.2"}, {"tagName": "v0.65.10"},
    {"tagName": "v0.65.1"}, {"tagName": "v0.64.25"}, {"tagName": "nightly"}, {"tagName": "cmux-rd-v0.2.11"},
    {"tagName": "v0.66.0", "isPrerelease": True}, {"tagName": "v0.67.0", "isDraft": True},
]


class SelectTests(unittest.TestCase):
    def test_only_older_stable_tags_newest_first(self):
        self.assertEqual(module.select(RELEASES, "v0.65.10", 3), ["v0.65.2.2", "v0.65.2.1", "v0.65.2"])

    def test_numeric_not_lexical_order(self):
        self.assertEqual(module.select(RELEASES, "v0.66.0", 1), ["v0.65.10"])

    def test_the_release_itself_is_never_a_base(self):
        self.assertNotIn("v0.65.2", module.select(RELEASES, "v0.65.2", 10))

    def test_dry_run_branch_takes_newest_stable(self):
        self.assertEqual(module.select(RELEASES, "main", 2), ["v0.65.10", "v0.65.2.2"])

    def test_drafts_prereleases_and_other_tracks_skipped(self):
        picked = module.select(RELEASES, "main", 100)
        for name in ("nightly", "cmux-rd-v0.2.11", "v0.66.0", "v0.67.0"):
            self.assertNotIn(name, picked)


if __name__ == "__main__":
    unittest.main()
