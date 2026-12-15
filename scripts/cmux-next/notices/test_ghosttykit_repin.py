#!/usr/bin/env python3
"""ghosttykit_repin.py: the one command a GhosttyNextKit pin author runs."""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

# tests/known_red.py: a skip against an issue that fails once its checked-in date passes.
_known_red_spec = importlib.util.spec_from_file_location(
    "known_red", Path(__file__).resolve().parents[3] / "tests" / "known_red.py")
_known_red = importlib.util.module_from_spec(_known_red_spec)
_known_red_spec.loader.exec_module(_known_red)
known_red = _known_red.known_red

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("ghosttykit_repin", HERE / "ghosttykit_repin.py")
assert SPEC and SPEC.loader
repin = importlib.util.module_from_spec(SPEC)
sys.modules["ghosttykit_repin"] = repin
SPEC.loader.exec_module(repin)

PIN = {"url": "u", "sha256": "1" * 64, "ghostty_revision": "a" * 40}
# Why the repository test is still red on 2026-12-02 (the date below moved in a reviewed change).
REPIN_PENDING = (
    ". Still red: link-set.json has had no app_link since #37461 dropped it on a pin change, and #65567 moved the pin to"
    " 6d518c727b2d (Ghostty dc2b9745) without ghosttykit_repin.py, so link-set.json, ghosttykit-macos-link-set.json and"
    " the Acknowledgements pane still name ead90aeb4d72 (#55394). The repin needs cmux-next-source-archive.yml's license"
    " tree at the pin; that workflow stops at 'Fetch list of the Ghostty CLI helper' (run 46262910934: the helper"
    " build fetched iterm2_themes) since #56519 put zig-fetch-all.sh (--fetch=all) before the helper build. Fix: that"
    " step, then ghosttykit_repin.py on a ghosttykit-pin/ branch at the pin (a Mac with Xcode, a cmux-ci iOS build)."
    " Owner: #65567's author (the pin), with #56519's for the fetch-list step"
)


class RepinTests(unittest.TestCase):
    def test_the_gitlink_must_name_the_pinned_revision(self) -> None:
        repin.check_pin_matches_gitlink(PIN, "a" * 40)
        with self.assertRaisesRegex(repin.RepinError, "same commit"):
            repin.check_pin_matches_gitlink(PIN, "b" * 40)

    def test_a_tree_for_another_revision_is_refused(self) -> None:
        self.assertIsNone(repin.tree_revision_error({"ghostty_revision": "a" * 40}, PIN, "7"))
        self.assertIn("run 7", repin.tree_revision_error({"ghostty_revision": "b" * 40}, PIN, "7"))

    @known_red(41322, "2026-12-16", "red on feat-cmux-next, line 52: check_repo() names 4 errors (link sets, app_link, pane)"
               + REPIN_PENDING)
    def test_the_repository_state_passes_check_repo(self) -> None:
        # The command ends with check-repo; the committed files are its output for today's pin.
        self.assertEqual(repin.ios.check_repo(), [])


if __name__ == "__main__":
    unittest.main()
