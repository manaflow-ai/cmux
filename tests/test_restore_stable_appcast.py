#!/usr/bin/env python3
"""scripts/stable-feed/restore.py writes only the planned stable feeds, only over the planned bytes."""
import contextlib
import importlib.util
import io
from pathlib import Path
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("restore", ROOT / "scripts/stable-feed/restore.py")
restore = importlib.util.module_from_spec(spec)
spec.loader.exec_module(restore)
WORKFLOW = (ROOT / ".github/workflows/restore-stable-appcast.yml").read_text()


class RestoreStableAppcast(unittest.TestCase):
    def setUp(self):
        self.live = {feed: restore.planned("2.0.0", feed) for feed in restore.FEEDS}
        self.puts = []

    def request(self, _endpoint, feed, method, body=b"", headers=None):
        if method == "PUT":
            self.assertEqual(headers, {"if-match": f"etag-{feed}"})
            self.puts.append(feed)
            self.live[feed] = body
        return self.live[feed], {"etag": f"etag-{feed}"}

    def run_action(self, action, status=lambda url: 200):
        with mock.patch.object(restore, "request", self.request), mock.patch.object(restore, "status", status), \
                contextlib.redirect_stdout(io.StringIO()):
            restore.run("https://r2.invalid", action)

    def test_check_writes_nothing(self):
        self.run_action("check")
        self.assertEqual(self.puts, [])

    def test_restore_then_undo_moves_all_three_and_the_legacy_feed_last(self):
        self.run_action("restore")
        self.assertEqual(self.puts, ["appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"])
        self.assertEqual(self.live, {feed: restore.planned("0.65.2.2", feed) for feed in restore.FEEDS})
        self.puts.clear()
        self.run_action("restore")
        self.assertEqual(self.puts, [], "a second restore wrote again")
        self.run_action("undo")
        self.assertEqual(self.live, {feed: restore.planned("2.0.0", feed) for feed in restore.FEEDS})

    def test_a_changed_live_feed_stops_before_any_write(self):
        self.live["appcast.xml"] = b"<rss>a newer release</rss>"
        with self.assertRaisesRegex(RuntimeError, "nothing written"):
            self.run_action("restore")
        self.assertEqual(self.puts, [])

    def test_a_missing_download_stops_before_any_write(self):
        def gone(url):
            raise OSError(f"{url}: HTTP Error 404")
        with self.assertRaises(OSError):
            self.run_action("restore", status=gone)
        self.assertEqual(self.puts, [])

    def test_a_planned_file_that_changed_in_the_repository_is_refused(self):
        with mock.patch.dict(restore.SHA256["0.65.2.2"], {"appcast.xml": "0" * 64}), \
                self.assertRaisesRegex(RuntimeError, "not the planned file"):
            restore.planned("0.65.2.2", "appcast.xml")

    def test_the_workflow_runs_only_by_hand_and_checks_by_default(self):
        triggers = WORKFLOW.split("\non:\n", 1)[1].split("\npermissions:", 1)[0]
        self.assertEqual([line for line in triggers.splitlines() if line.startswith("  ") and line[2] != " "], ["  workflow_dispatch:"])
        self.assertIn("default: check", triggers)
        self.assertIn("environment: release", WORKFLOW)
        self.assertIn("group: stable-appcast-publication", WORKFLOW)


if __name__ == "__main__":
    unittest.main()
