"""The update e2e's feed and DMG GETs survive one dropped connection.

Run 48686913014 (stable-next update e2e, 2026-12-11 01:03Z) failed its whole 40-minute job on one 30 s connect
timeout to the Stable appcast (`feed_items` -> `fetch(opts.feed, timeout=30)` -> `<urlopen error timed out>`);
the four scheduled runs before it were green. A transport failure (connect or read timeout, reset, refused) or a
5xx is tried again, a bounded number of times, each retry printed; a 4xx is the feed's answer and fails at once.
"""
import contextlib
import importlib.util
import io
from pathlib import Path
import socket
import sys
import unittest
import urllib.error
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cmux-next/update-e2e.py"
spec = importlib.util.spec_from_file_location("update_e2e_fetch_retry", SCRIPT)
harness = importlib.util.module_from_spec(spec)
with patch.object(sys, "argv", [str(SCRIPT), "--channel", "stable"]):
    spec.loader.exec_module(harness)

FEED = b"""<rss><channel>
<item><sparkle:version>200</sparkle:version><enclosure url="https://feed.invalid/200.dmg" length="1"/></item>
<item><sparkle:version>100</sparkle:version><enclosure url="https://feed.invalid/100.dmg" length="1"/></item>
</channel></rss>"""


class SlowRead(io.BytesIO):
    """An answer whose body read times out (the connect worked, the bytes never came)."""

    def read(self, *args):
        raise TimeoutError("timed out")


class FakeUrlopen:
    """urlopen whose answers are taken in order: an exception is raised, bytes are an answer, a SlowRead is returned."""

    def __init__(self, *answers):
        self.answers = list(answers)
        self.calls = 0

    def __call__(self, request, timeout=None):
        self.calls += 1
        answer = self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]
        if isinstance(answer, BaseException):
            raise answer
        return answer if isinstance(answer, io.BytesIO) else io.BytesIO(answer)


def connect_timeout():
    return urllib.error.URLError(socket.timeout("timed out"))


def http_error(code):
    return urllib.error.HTTPError("https://feed.invalid/appcast.xml", code, "status", {}, None)


class FeedFetchRetryTests(unittest.TestCase):
    def feed_items(self, urlopen):
        out, sleeps = io.StringIO(), []
        with patch.object(harness.urllib.request, "urlopen", urlopen), \
                patch.object(harness.time, "sleep", sleeps.append), contextlib.redirect_stdout(out):
            try:
                return harness.feed_items(), out.getvalue(), sleeps
            except Exception as error:  # the caller asserts on it
                return error, out.getvalue(), sleeps

    def test_a_connect_timeout_once_is_tried_again(self):
        urlopen = FakeUrlopen(connect_timeout(), FEED)
        items, out, sleeps = self.feed_items(urlopen)
        self.assertIsInstance(items, list, out)
        self.assertEqual([i["build"] for i in items], ["200", "100"])
        self.assertEqual(urlopen.calls, 2)
        self.assertIn("timed out", out)
        self.assertIn("try 1 of 3", out)
        self.assertEqual(len(sleeps), 1)

    def test_a_body_read_timeout_once_is_tried_again(self):
        urlopen = FakeUrlopen(SlowRead(), FEED)
        items, out, _ = self.feed_items(urlopen)
        self.assertIsInstance(items, list, out)
        self.assertEqual(urlopen.calls, 2)

    def test_a_reset_and_a_503_are_tried_again(self):
        urlopen = FakeUrlopen(urllib.error.URLError(ConnectionResetError(54, "reset")), http_error(503), FEED)
        items, out, _ = self.feed_items(urlopen)
        self.assertIsInstance(items, list, out)
        self.assertEqual(urlopen.calls, 3)

    def test_a_feed_that_stays_down_fails_after_three_tries(self):
        urlopen = FakeUrlopen(connect_timeout())
        error, out, sleeps = self.feed_items(urlopen)
        self.assertIsInstance(error, urllib.error.URLError)
        self.assertEqual(urlopen.calls, 3)
        self.assertEqual(len(sleeps), 2)
        # Bounded well under the step's 40 minutes: 3 x 30 s socket waits plus the pauses.
        self.assertLess(sum(sleeps), 60)

    def test_a_404_is_the_answer_and_is_not_tried_again(self):
        urlopen = FakeUrlopen(http_error(404))
        error, _, sleeps = self.feed_items(urlopen)
        self.assertIsInstance(error, urllib.error.HTTPError)
        self.assertEqual(urlopen.calls, 1)
        self.assertEqual(sleeps, [])


if __name__ == "__main__":
    unittest.main()
