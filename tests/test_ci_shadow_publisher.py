#!/usr/bin/env python3
"""scripts/ci/shadow_publisher.py: feed parsing, pointer pick, bundle-hash verdict, and never failing."""
import importlib.util
import os
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "scripts" / "ci" / "shadow_publisher.py"
spec = importlib.util.spec_from_file_location("shadow_publisher", SCRIPT)
sp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sp)

FEED = """<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:cmux="https://cmux.com/xml-namespaces/cmux" version="2.0"><channel>
<item><sparkle:version>10</sparkle:version><cmux:sourceCommit>aaa1111</cmux:sourceCommit>
<enclosure url="https://f.example/nightly-next/cmux-arm64-10.dmg" length="5"/></item>
<item><sparkle:version>9</sparkle:version><enclosure url="https://f.example/nightly-next/cmux-arm64-9.dmg" length="4"/></item>
</channel></rss>"""


class ShadowPublisherTest(unittest.TestCase):
    def test_feed_newest_item(self):
        item = sp.newest_feed_item(FEED)
        self.assertEqual((item["build"], item["dmg_name"], item["source_commit"]), ("10", "cmux-arm64-10.dmg", "aaa1111"))

    def test_pointer_is_newest_commit_with_a_manifest(self):
        digests = {"c3": "d1", "c2": "d2", "c1": "d2"}
        manifests = {"d2": {"bundle_sha256": "h2"}}
        got = sp.pick_pointer(["c3", "c2", "c1"], digests.get, manifests.get)
        self.assertEqual(got, ("c2", "d2", {"bundle_sha256": "h2"}))
        self.assertIsNone(sp.pick_pointer(["c3"], digests.get, manifests.get))

    def test_verdicts(self):
        item = {"build": "10", "dmg_name": "x.dmg"}
        pointer = ("c", "d", {"bundle_sha256": "h"})
        self.assertEqual(sp.verdict(pointer, item, {"bundle_sha256": "h"}, "h")["verdict"], "match")
        self.assertEqual(sp.verdict(pointer, item, {"bundle_sha256": "h"}, "z")["verdict"], "MISMATCH")
        self.assertEqual(sp.verdict(pointer, item, None, None)["verdict"], "no-manifest-for-feed-build")
        self.assertEqual(sp.verdict(pointer, item, {"bundle_sha256": "h"}, None)["verdict"], "feed-bundle-unreadable")

    def test_errors_exit_zero(self):
        env = {**os.environ, "NIGHTLY_NEXT_FEED_BASE": "http://127.0.0.1:9/nightly-next"}
        result = subprocess.run([sys.executable, str(SCRIPT), "--ref", "HEAD"], env=env, capture_output=True, text=True, timeout=120)
        self.assertEqual(result.returncode, 0)
        self.assertIn('"verdict": "error"', result.stdout)


if __name__ == "__main__":
    unittest.main()
