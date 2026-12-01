#!/usr/bin/env python3
"""scripts/cmux-next/release_candidate.py: RC numbering, build numbers, the Info.plist pin, the commit message."""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/release_candidate.py"
spec = importlib.util.spec_from_file_location("release_candidate", SCRIPT)
rc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rc)

SHA = "f06afba3" + "0" * 32


class Numbering(unittest.TestCase):
    def test_continues_from_hand_made_branches_and_releases(self):
        branches = ["rc/cmux-next-dry-1", "rc/cmux-next-handoff-dry-7", "rc/cmux-next-handoff-dry-9",
                    "rc/cmux-next-ios-appstore-100"]
        tags = ["rc7-b114", "rc8-b115", "rc9-b116"]
        self.assertEqual(rc.next_rc_number(branches, tags), 10)
        self.assertEqual(rc.last_rc_build(tags), 116)

    def test_a_pushed_branch_without_a_release_still_takes_its_number(self):
        self.assertEqual(rc.next_rc_number(["rc/cmux-next-rc-12"], ["rc9-b116"]), 13)

    def test_first_ever(self):
        self.assertEqual(rc.next_rc_number([], []), 1)
        self.assertEqual(rc.last_rc_build([]), 0)


class BuildNumber(unittest.TestCase):
    def test_above_every_rc_and_classic(self):
        self.assertEqual(rc.next_build(116, 113, 108), 117)
        self.assertEqual(rc.next_build(116, 130, 108), 131)

    def test_project_version_already_above_both_is_used_as_is(self):
        self.assertEqual(rc.next_build(116, 113, 140), 140)

    def test_classic_build_reads_the_newest_item(self):
        feed = "<item><sparkle:version>112</sparkle:version></item><item><sparkle:version> 113 </sparkle:version></item>"
        self.assertEqual(rc.classic_build(feed), 113)
        with self.assertRaises(rc.Refused):
            rc.classic_build("<rss/>")

    def test_project_version_must_agree(self):
        self.assertEqual(rc.project_version("CURRENT_PROJECT_VERSION = 108;\nCURRENT_PROJECT_VERSION = 108;"), 108)
        with self.assertRaises(rc.Refused):
            rc.project_version("CURRENT_PROJECT_VERSION = 108;\nCURRENT_PROJECT_VERSION = 109;")


class InfoPlist(unittest.TestCase):
    def test_pins_the_real_info_plist(self):
        text = (ROOT / "Resources/Info.plist").read_text()
        pinned = rc.pin_build(text, 117)
        self.assertIn("<key>CFBundleVersion</key>\n\t<string>117</string>", pinned)
        self.assertIn("$(MARKETING_VERSION)", pinned)
        # Only that one line changes.
        diff = [(a, b) for a, b in zip(text.splitlines(), pinned.splitlines()) if a != b]
        self.assertEqual(len(diff), 1)

    def test_refuses_an_ambiguous_plist(self):
        with self.assertRaises(rc.Refused):
            rc.pin_build("<dict></dict>", 117)


class Message(unittest.TestCase):
    def test_round_trip_and_skip_ci(self):
        message = rc.commit_message(10, 117, SHA)
        self.assertIn("[skip ci]", message.splitlines()[0])
        self.assertEqual(rc.parse_message(message), (10, 117, SHA))
        self.assertEqual(rc.release_tag(10, 117), "rc10-b117")
        self.assertRegex(f"{rc.BRANCH_PREFIX}10", rc.RC_BRANCH)

    def test_refuses_a_hand_made_commit(self):
        with self.assertRaises(rc.Refused):
            rc.parse_message("RC: build 115 for the classic handoff dry run [skip ci]")


if __name__ == "__main__":
    unittest.main()
