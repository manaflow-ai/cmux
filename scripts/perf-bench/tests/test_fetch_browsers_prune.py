#!/usr/bin/env python3
"""fetch_browsers.py never prunes a cached app version another step is using (cmux17, 2026-11-30): the cache is
the account's, shared by every step on the Mac, and a fetch of a newer cmux-nightly removed every other version
folder, so a running cpu-duress step lost its bundle's Contents/Info.plist seconds after fetching it. Now a fetch
removes only versions no fetch has used in PRUNE_UNUSED_S, and each use touches its folder.
Run: python3 -I scripts/perf-bench/tests/test_fetch_browsers_prune.py"""
import os, stat, sys, tempfile, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
import fetch_browsers as fb  # noqa: E402


def version(parent, name, used):
    """A version folder as the cache keeps it (read-only bundle inside), last used at USED."""
    app = os.path.join(parent, name, "Fake.app", "Contents")
    os.makedirs(app)
    with open(os.path.join(app, "Info.plist"), "w") as handle:
        handle.write("x")
    for root, dirs, files in os.walk(os.path.join(parent, name, "Fake.app"), topdown=False):
        for item in files + dirs:
            os.chmod(os.path.join(root, item), stat.S_IRUSR | stat.S_IXUSR)
    os.utime(os.path.join(parent, name), (used, used))
    return os.path.join(parent, name)


class PruneUnused(unittest.TestCase):
    def test_keeps_recent_and_current_removes_stale(self):
        with tempfile.TemporaryDirectory() as parent:
            now = 1_000_000.0
            in_use = version(parent, "100", now - 60)  # a running step fetched it a minute ago
            stale = version(parent, "90", now - fb.PRUNE_UNUSED_S - 1)
            current = version(parent, "101", now - fb.PRUNE_UNUSED_S - 1)
            gone = fb.prune_unused(parent, keep="101", now=now)
            self.assertEqual(gone, ["90"])
            self.assertTrue(os.path.exists(os.path.join(in_use, "Fake.app", "Contents", "Info.plist")))
            self.assertTrue(os.path.isdir(current))
            self.assertFalse(os.path.exists(stale))

    def test_missing_parent(self):
        self.assertEqual(fb.prune_unused("/nonexistent/fetch-browsers-cache", keep="1"), [])


if __name__ == "__main__":
    unittest.main()
