#!/usr/bin/env python3
"""scripts/ci/shadow_release_publisher.py: the pick, the real-feed side, the comparison row, the shadow feed.
Fixtures only: no git, no network."""
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts" / "ci"))
import shadow_release_publisher as shadow  # noqa: E402

PREFIX = "nightly-next/"
C1, C2, C3 = "1" * 40, "2" * 40, "3" * 40  # newest first: C1 is the head
D_OLD, D_NEW = "a" * 64, "b" * 64
BUNDLE_OLD, BUNDLE_NEW = "e" * 64, "f" * 64


def manifest(digest, commit, bundle):
    return json.dumps({"schema": 1, "app_input_digest": digest, "commit": commit, "bundle_sha256": bundle,
                       "bundle_name": "cmux-next-arm64-7.dmg", "notarization_submission_id": None}).encode()


def store(objects):
    return lambda key: objects.get(key)


def feed(*entries):
    body = "".join(f"<item><sparkle:version>{build}</sparkle:version>"
                   f"<cmux:sourceCommit>{sha}</cmux:sourceCommit><enclosure url='x'/></item>"
                   for build, sha in entries)
    return f"<rss><channel>{body}</channel></rss>".encode()


class PickTest(unittest.TestCase):
    def test_newest_commit_with_a_manifest_reuses_an_older_build(self):
        # C1 changed no app input since C2 (same digest); C2 was built and notarized.
        digests = {C1: D_NEW, C2: D_NEW, C3: D_OLD}
        objects = {shadow.manifest_key(PREFIX, D_NEW): manifest(D_NEW, C2, BUNDLE_NEW)}
        got = shadow.pick([C1, C2, C3], digests.get, store(objects), PREFIX)
        self.assertEqual(got["commit"], C1)
        self.assertEqual(got["built_commit"], C2)
        self.assertTrue(got["reused_build"])
        self.assertEqual(got["behind"], 0)

    def test_skips_commits_with_no_manifest(self):
        digests = {C1: D_NEW, C2: D_NEW, C3: D_OLD}
        objects = {shadow.manifest_key(PREFIX, D_OLD): manifest(D_OLD, C3, BUNDLE_OLD)}
        got = shadow.pick([C1, C2, C3], digests.get, store(objects), PREFIX)
        self.assertEqual((got["commit"], got["behind"], got["reused_build"]), (C3, 2, False))

    def test_a_manifest_for_another_digest_is_not_usable(self):
        objects = {shadow.manifest_key(PREFIX, D_NEW): manifest(D_OLD, C2, BUNDLE_NEW)}
        self.assertIsNone(shadow.pick([C1], {C1: D_NEW}.get, store(objects), PREFIX))

    def test_nothing_built(self):
        self.assertIsNone(shadow.pick([C1, C2], {C1: D_NEW, C2: D_OLD}.get, store({}), PREFIX))


class CompareTest(unittest.TestCase):
    def setUp(self):
        self.objects = {shadow.manifest_key(PREFIX, D_NEW): manifest(D_NEW, C2, BUNDLE_NEW),
                        shadow.manifest_key(PREFIX, D_OLD): manifest(D_OLD, C3, BUNDLE_OLD)}
        self.digests = {C1: D_NEW, C2: D_NEW, C3: D_OLD}

    def test_real_side_reads_the_newest_item(self):
        real = shadow.real_side(feed((6, C3), (7, C2)), self.digests.get, store(self.objects), PREFIX)
        self.assertEqual((real["build"], real["source_commit"], real["bundle_sha256"]), (7, C2, BUNDLE_NEW))

    def test_published_build_survives_feed_rollover(self):
        published = shadow.publication({"SHADOW_PUBLISHED_BUILD": "7", "SHADOW_PUBLISHED_SHA": C2})
        real = shadow.real_side(feed((9, C1), (8, C3)), self.digests.get, store(self.objects), PREFIX,
                                published=published)
        self.assertEqual((real["build"], real["source_commit"], real["bundle_sha256"]), (7, C2, BUNDLE_NEW))

    def test_rebuild_does_not_inherit_the_first_build_hash(self):
        pick = shadow.pick([C1], self.digests.get, store(self.objects), PREFIX)
        real = shadow.real_side(feed((8, C2)), self.digests.get, store(self.objects), PREFIX)
        self.assertIsNone(real["bundle_sha256"])
        row = shadow.compare(pick, real, C1, "9", "t")
        self.assertEqual((row["match"], row["match_by"]), (False, "build"))
        self.assertIn(b"shadowUnsigned", shadow.shadow_feed(pick, feed((8, C2))))

    def test_incomplete_receipt_never_falls_back_to_the_latest_feed(self):
        self.assertIsNone(shadow.publication({}))
        for env in [{"SHADOW_PUBLISHED_SHA": C1}, {"SHADOW_PUBLISHED_BUILD": "7"},
                    {"SHADOW_PUBLISHED_BUILD": "", "SHADOW_PUBLISHED_SHA": ""}]:
            with self.assertRaises(ValueError):
                shadow.publication(env)

    def test_match_and_mismatch(self):
        pick = shadow.pick([C1, C2, C3], self.digests.get, store(self.objects), PREFIX)
        same = shadow.real_side(feed((7, C2)), self.digests.get, store(self.objects), PREFIX)
        behind = shadow.real_side(feed((6, C3)), self.digests.get, store(self.objects), PREFIX)
        self.assertTrue(shadow.compare(pick, same, C1, "9", "t")["match"])
        self.assertFalse(shadow.compare(pick, behind, C1, "9", "t")["match"])

    def test_unknown_when_a_side_has_no_manifest(self):
        real = shadow.real_side(None, self.digests.get, store(self.objects), PREFIX)
        self.assertIsNone(shadow.compare(None, real, C1, "9", "t")["match"])
        self.assertIsNone(real["build"])

    def test_matches_by_build_when_the_real_feed_has_no_source_commit(self):
        # The real nightly-next feed lists no cmux:sourceCommit, so its manifest is unknown;
        # the bundle name's build number (cmux-next-arm64-7.dmg) still compares.
        pick = shadow.pick([C1, C2, C3], self.digests.get, store(self.objects), PREFIX)
        bare = lambda build: f"<rss><channel><item><sparkle:version>{build}</sparkle:version></item></channel></rss>".encode()
        same = shadow.real_side(bare(7), self.digests.get, store(self.objects), PREFIX)
        stale = shadow.real_side(bare(6), self.digests.get, store(self.objects), PREFIX)
        row = shadow.compare(pick, same, C1, "9", "t")
        self.assertEqual((row["match"], row["match_by"], row["shadow_build"]), (True, "build", 7))
        self.assertFalse(shadow.compare(pick, stale, C1, "9", "t")["match"])

    def test_bundle_sha_wins_over_build(self):
        pick = shadow.pick([C1, C2, C3], self.digests.get, store(self.objects), PREFIX)
        same = shadow.real_side(feed((7, C2)), self.digests.get, store(self.objects), PREFIX)
        self.assertEqual(shadow.compare(pick, same, C1, "9", "t")["match_by"], "bundle_sha256")


class FeedTest(unittest.TestCase):
    def test_copies_the_real_signed_item_for_the_built_commit(self):
        pick = {"commit": C1, "built_commit": C2, "digest": D_NEW, "bundle_sha256": BUNDLE_NEW, "bundle_name": "x-7.dmg"}
        out = shadow.shadow_feed(pick, feed((6, C3), (7, C2)))
        self.assertIn(f"<cmux:sourceCommit>{C2}</cmux:sourceCommit>".encode(), out)
        self.assertNotIn(C3.encode(), out)
        self.assertIn(b"no app reads this", out)

    def test_stub_when_the_real_feed_no_longer_lists_it(self):
        pick = {"commit": C1, "built_commit": C2, "digest": D_NEW, "bundle_sha256": BUNDLE_NEW, "bundle_name": "x-7.dmg"}
        out = shadow.shadow_feed(pick, feed((8, C3)))
        self.assertIn(b"<cmux:shadowUnsigned>x-7.dmg</cmux:shadowUnsigned>", out)


class SafetyTest(unittest.TestCase):
    def test_main_never_fails(self):
        self.assertEqual(shadow.main(["--dry-run"]), 0)  # no store environment: logged and skipped


if __name__ == "__main__":
    unittest.main()
