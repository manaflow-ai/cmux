#!/usr/bin/env python3
"""Provenance regressions: an app source cannot stand in for its daemon source."""
from __future__ import annotations

import hashlib
import importlib.util
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cmux-next/auto-journal-nightly-artifact.py"
spec = importlib.util.spec_from_file_location("journal_artifact", SCRIPT)
artifact = importlib.util.module_from_spec(spec)
spec.loader.exec_module(artifact)

BUILD = "4592220755201"


class FeedTests(unittest.TestCase):
    def feed(self, url=None, signature="signed"):
        url = url or f"https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-{BUILD}.dmg"
        return (f'<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                f'<channel><item><sparkle:version>{BUILD}</sparkle:version>'
                f'<enclosure url="{url}" length="123" sparkle:edSignature="{signature}"/>'
                '</item></channel></rss>').encode()

    def test_explicit_build_must_be_published_and_signed(self):
        self.assertEqual(artifact.pick_build(self.feed(), BUILD)["length"], "123")
        for xml, build in [(self.feed(), "4592220755202"), (self.feed(signature=""), BUILD),
                           (self.feed("https://example.com/nightly.dmg"), BUILD)]:
            with self.subTest(build=build, xml=xml), self.assertRaises(ValueError):
                artifact.pick_build(xml, build)

    def test_rolled_off_build_names_what_the_feed_holds(self):
        with self.assertRaisesRegex(ValueError, f"4592220755202 is not in the feed .*holds {BUILD}"):
            artifact.pick_build(self.feed(), "4592220755202")

    def test_no_build_picks_the_newest_numbered_one(self):
        older = self.feed().split(b"<channel>")[1].split(b"</channel>")[0].replace(BUILD.encode(), b"4592220755100")
        xml = self.feed().replace(b"</channel>", older + b"</channel>")
        self.assertEqual(artifact.newest_build(xml), BUILD)
        with self.assertRaisesRegex(ValueError, "no numbered NIGHTLY"):
            artifact.newest_build(b"<rss><channel></channel></rss>")

    def test_no_build_skips_newer_builds_without_signed_notes(self):
        older = self.feed().split(b"<channel>")[1].split(b"</channel>")[0].replace(BUILD.encode(), b"4592220755100")
        xml = self.feed().replace(b"</channel>", older + b"</channel>")
        signed = {"4592220755100": "a" * 40}
        self.assertEqual(artifact.newest_proven_build(xml, signed.get), ("4592220755100", [BUILD]))
        self.assertEqual(artifact.newest_proven_build(xml, lambda b: "a" * 40), (BUILD, []))
        with self.assertRaisesRegex(ValueError, f"no build in the feed has signed release notes .*{BUILD}"):
            artifact.newest_proven_build(xml, lambda b: None)

    def test_published_subdirectory_and_enclosure_version(self):
        url = f"https://files-next.cmux.com/nightly-next/next/cmux-nightly-next-macos-arm64-{BUILD}.dmg"
        xml = self.feed(url).replace(f"<sparkle:version>{BUILD}</sparkle:version>".encode(), b"")
        xml = xml.replace(b"<enclosure ", f'<enclosure sparkle:version="{BUILD}" '.encode())
        self.assertEqual(artifact.pick_build(xml, BUILD)["url"], url)

    def test_duplicate_build_and_lookalike_origin_are_rejected(self):
        xml = self.feed().replace(b"</channel>", self.feed().split(b"<channel>")[1].split(b"</channel>")[0] + b"</channel>")
        with self.assertRaises(ValueError):
            artifact.pick_build(xml, BUILD)
        for url in (f"https://files-next.cmux.com.evil.test/nightly-next/cmux-nightly-next-macos-arm64-{BUILD}.dmg",
                    f"https://files-next.cmux.com@evil.test/nightly-next/cmux-nightly-next-macos-arm64-{BUILD}.dmg"):
            with self.subTest(url=url), self.assertRaises(ValueError):
                artifact.pick_build(self.feed(url), BUILD)


class AppTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.git("init", "-q")
        self.old = self.commit("before journal support")
        self.required = self.commit("journal support")
        self.source = self.commit("app update")
        self.app = self.root / "cmux NIGHTLY.app"
        self.binary = self.app / "Contents/Resources/bin/cmux-tui"
        self.binary.parent.mkdir(parents=True)
        self.binary.write_bytes(b"signed daemon fixture")
        self.binary.chmod(0o755)
        self.version = self.binary.parent / "cmux-tui.version"
        self.version.write_text(f"commit={self.required}\n")
        self.plist = self.app / "Contents/Info.plist"
        with self.plist.open("wb") as handle:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.nightly",
                          "CFBundleVersion": BUILD, "CMUXCommit": self.source[:7]}, handle)

    def git(self, *args):
        env = dict(os.environ, GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                   GIT_AUTHOR_NAME="test", GIT_AUTHOR_EMAIL="test@example.invalid",
                   GIT_COMMITTER_NAME="test", GIT_COMMITTER_EMAIL="test@example.invalid")
        return subprocess.check_output(["git", "-C", str(self.repo),
                                        "-c", "core.hooksPath=/dev/null", *args],
                                       env=env, text=True, stderr=subprocess.DEVNULL).strip()

    def commit(self, message):
        self.git("commit", "--allow-empty", "-qm", message)
        return self.git("rev-parse", "HEAD")

    def receipt(self):
        return artifact.app_receipt(self.app, BUILD, self.source, self.repo, self.required)

    def test_records_distinct_sources_and_actual_binary_hash(self):
        receipt = self.receipt()
        self.assertEqual(receipt["source_sha"], self.source)
        self.assertEqual(receipt["daemon_source_sha"], self.required)
        self.assertEqual(receipt["binary_sha256"], hashlib.sha256(self.binary.read_bytes()).hexdigest())
        self.binary.write_bytes(b"different binary")
        self.assertNotEqual(self.receipt()["binary_sha256"], receipt["binary_sha256"])

    def test_new_app_cannot_hide_daemon_missing_product_change(self):
        self.version.write_text(f"commit={self.old}\n")
        with self.assertRaises(subprocess.CalledProcessError):
            self.receipt()

    def test_wrong_app_build_is_rejected(self):
        with self.assertRaises(ValueError):
            artifact.app_receipt(self.app, "4592220755202", self.source, self.repo, self.required)

    def test_daemon_alias_cannot_escape_verified_app(self):
        outside = self.root / "foreign-daemon"
        self.binary.rename(outside)
        self.binary.symlink_to(outside)
        with self.assertRaises(ValueError):
            self.receipt()

    def test_app_receipt_does_not_itself_claim_signature_or_recovery_pass(self):
        receipt = self.receipt()
        self.assertNotIn("published", receipt)
        self.assertNotIn("status", receipt)


if __name__ == "__main__":
    unittest.main()
