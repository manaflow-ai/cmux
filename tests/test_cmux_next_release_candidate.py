#!/usr/bin/env python3
"""scripts/cmux-next/release_candidate.py: RC numbering, build numbers, the Info.plist pin, the commit message."""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/release_candidate.py"
TEST_FEED_SCRIPT = ROOT / "scripts/cmux-next/classic-handoff-test-feed.py"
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
        with self.assertRaises(rc.Refused):
            rc.plist_pins(text)  # feat-cmux-next itself is not an RC commit
        pinned = rc.pin_build(text, 117, "1.0.0")
        self.assertIn("<key>CFBundleVersion</key>\n\t<string>117</string>", pinned)
        self.assertIn("<key>CFBundleShortVersionString</key>\n\t<string>1.0.0</string>", pinned)
        self.assertEqual(rc.plist_pins(pinned), ("1.0.0", 117))
        # Only those two lines change.
        diff = [(a, b) for a, b in zip(text.splitlines(), pinned.splitlines()) if a != b]
        self.assertEqual(len(diff), 2)

    def test_refuses_an_ambiguous_plist_or_version(self):
        with self.assertRaises(rc.Refused):
            rc.pin_build("<dict></dict>", 117, "1.0.0")
        with self.assertRaises(rc.Refused):
            rc.pin_build((ROOT / "Resources/Info.plist").read_text(), 117, "1.0")

    def test_marketing_version_of_the_real_project(self):
        self.assertRegex(rc.marketing_version((ROOT / "cmux.xcodeproj/project.pbxproj").read_text()), rc.SEMVER)

    def test_the_monotonic_guard_reads_the_pin(self):
        # promote tags the RC's tree; the tag push's guard must compare the pinned build.
        guard = (ROOT / "tests/test_ci_sparkle_build_monotonic.sh").read_text()
        self.assertIn("CMUX_SPARKLE_INFO_PLIST", guard)
        self.assertIn("Resources/Info.plist", guard)


class Message(unittest.TestCase):
    def test_round_trip_and_skip_ci(self):
        message = rc.commit_message(10, "1.0.0", 117, SHA)
        self.assertIn("[skip ci]", message.splitlines()[0])
        self.assertEqual(rc.parse_message(message), (10, "1.0.0", 117, SHA))
        self.assertEqual(rc.release_tag(10, 117), "rc10-b117")
        self.assertRegex(f"{rc.BRANCH_PREFIX}10", rc.RC_BRANCH)

    def test_release_commit_never_skips_ci(self):
        # GitHub starts no push workflow for a tag on a [skip ci] commit, so the tag push would publish nothing.
        message = rc.release_message(10, "1.0.0", 117, SHA)
        self.assertNotIn("skip ci", message.lower())
        self.assertNotIn("ci skip", message.lower())
        self.assertIn(SHA, message)

    def test_refuses_a_hand_made_commit(self):
        with self.assertRaises(rc.Refused):
            rc.parse_message("RC: build 115 for the classic handoff dry run [skip ci]")


class RemoteAndTuiGate(unittest.TestCase):
    def test_matches_repo_remote(self):
        for url in (
            "https://github.com/manaflow-ai/cmux.git",
            "https://github.com/manaflow-ai/cmux",
            "git@github.com:manaflow-ai/cmux.git",
            "git@github.com:manaflow-ai/cmux",
            "ssh://git@github.com/manaflow-ai/cmux.git",
        ):
            self.assertTrue(rc.matches_repo_remote(url), url)
        for url in (
            "https://github.com/other/cmux.git",
            "git@github.com:manaflow-ai/cmux-next-handoff-test.git",
            "",
        ):
            self.assertFalse(rc.matches_repo_remote(url), url)

    def test_cut_refuses_unpublished_cmux_tui_tree_by_default(self):
        fake_plan = {
            "rc": 10, "build": 117, "version": "1.0.0", "source": SHA,
            "branch": "rc/cmux-next-rc-10", "tag": "rc10-b117",
            "last_rc_build": 116, "classic_build": 113, "project_version": 108,
            "tui": {"key": "b" * 40, "status": "missing", "commit": None, "detail": ""},
        }
        args = type("Args", (), {
            "sha": None, "build": None, "version": None, "yes": True, "allow_unpublished_tui": False,
        })()
        with mock.patch.object(rc, "make_plan", return_value=fake_plan):
            with self.assertRaisesRegex(rc.Refused, "not published yet"):
                rc.cmd_cut(args)


class TestFeedRewriter(unittest.TestCase):
    DRY_RUN_APPCAST = """<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <title>cmux</title>
    <item>
      <title>1.0.0</title>
      <pubDate>Tue, 01 Dec 2026 00:00:00 +0000</pubDate>
      <sparkle:fullReleaseNotesLink>https://github.com/manaflow-ai/cmux/releases/tag/rc/cmux-next-rc-10</sparkle:fullReleaseNotesLink>
      <sparkle:version>117</sparkle:version>
      <sparkle:shortVersionString>1.0.0</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <enclosure url="https://github.com/manaflow-ai/cmux/releases/download/rc/cmux-next-rc-10/cmux-macos.dmg" length="300000000" type="application/octet-stream" sparkle:edSignature="SIGFULL=="/>
      <sparkle:deltas>
        <enclosure url="https://github.com/manaflow-ai/cmux/releases/download/rc/cmux-next-rc-10/cmux-macos-117-113.delta" sparkle:deltaFrom="113" length="50000000" type="application/octet-stream" sparkle:edSignature="SIGDELTA=="/>
      </sparkle:deltas>
    </item>
  </channel>
</rss>
"""

    def _run_feed(self, xml_text: str, extra_args: list[str] | None = None) -> tuple[subprocess.CompletedProcess, str]:
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "dry.xml"
            out = Path(tmp) / "out.xml"
            src.write_text(xml_text, encoding="utf-8")
            cmd = [
                sys.executable, "-I", str(TEST_FEED_SCRIPT),
                "--appcast", str(src),
                "--dmg-url", "https://github.com/manaflow-ai/cmux-next-handoff-test/releases/download/rc10-b117/cmux-macos.dmg",
                "--out", str(out),
                *(extra_args or []),
            ]
            done = subprocess.run(cmd, capture_output=True, text=True, check=False)
            return done, out.read_text(encoding="utf-8") if out.exists() else ""

    def test_strips_deltas_and_rewrites_release_notes_link(self):
        notes_url = "https://github.com/manaflow-ai/cmux-next-handoff-test/releases/tag/rc10-b117"
        done, written = self._run_feed(self.DRY_RUN_APPCAST, ["--release-notes-url", notes_url])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("manaflow-ai/cmux/releases/", written)
        self.assertNotIn("deltas", written)
        root = ET.fromstring(written)
        ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
        item = root.find("./channel/item")
        self.assertIsNotNone(item)
        self.assertEqual(item.findtext("sparkle:fullReleaseNotesLink", namespaces=ns), notes_url)
        self.assertEqual(item.findtext("sparkle:hardwareRequirements", namespaces=ns), "arm64")
        self.assertEqual(item.find("enclosure").get(f"{{{ns['sparkle']}}}edSignature"), "SIGFULL==")

    def test_drops_production_release_notes_link_when_not_overridden(self):
        done, written = self._run_feed(self.DRY_RUN_APPCAST)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("manaflow-ai/cmux/releases/", written)
        self.assertNotIn("fullReleaseNotesLink", written)

    def test_refuses_production_url_in_other_element(self):
        leaked = self.DRY_RUN_APPCAST.replace(
            "<title>1.0.0</title>",
            "<title>1.0.0</title><link>https://files.cmux.com/stable/appcast.xml</link>",
        )
        done, _ = self._run_feed(leaked)
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("production URL", done.stderr)


class WorkflowContracts(unittest.TestCase):
    def test_release_workflow_stamps_cmux_commit_and_skips_ios_screenshots_on_rc_dry_run(self):
        text = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn('Add :CMUXCommit string ${GITHUB_SHA}', text)
        self.assertIn("startsWith(github.ref, 'refs/heads/rc/cmux-next-')", text)

    def test_nightly_workflow_excludes_cmux_next_rc_branches(self):
        workflow = (ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8")
        decide = (ROOT / "scripts/ci/nightly-steps/decide.cjs").read_text(encoding="utf-8")
        self.assertIn('"!rc/cmux-next-**"', workflow)
        self.assertIn("scripts/ci/nightly-steps/decide.cjs", workflow)
        self.assertIn("!requestedRef.startsWith('rc/cmux-next-')", decide)


if __name__ == "__main__":
    unittest.main()
