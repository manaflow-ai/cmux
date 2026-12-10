#!/usr/bin/env python3
"""The CI-scripts step's codeload fallback ends on a stall, not on a short total clock.

Run 48569763423 (nightly-next-one): both git tries stalled, then codeload was cut by
`--max-time 60` with 8.7 of the 9.6 MB tarball received, and the job ran without its
nightly-steps scripts. A total bound under the time a slow runner needs for the whole
tarball fails a download that is moving; the stall bound (--speed-limit/--speed-time)
is what catches a dead one.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
NIGHTLY = ROOT / ".github" / "workflows" / "nightly.yml"
# The tarball is about 10 MB; a slow runner measured 145 KB/s. The total bound must let
# 10 MB through at 32 KB/s.
TARBALL_BYTES = 10 * 1024 * 1024
SLOWEST_BYTES_PER_SECOND = 32 * 1024


def codeload_curls():
    text = NIGHTLY.read_text()
    return [m.group(0) for m in re.finditer(r"curl (?:[^\n]*\\\n)*[^\n]*codeload\.github\.com", text)]


class CodeloadBound(unittest.TestCase):
    def test_there_is_a_codeload_fallback(self):
        self.assertTrue(codeload_curls(), "no codeload fallback curl in nightly.yml")

    def test_the_total_bound_lets_a_slow_runner_finish(self):
        need = TARBALL_BYTES / SLOWEST_BYTES_PER_SECOND
        for cmd in codeload_curls():
            m = re.search(r"--max-time (\d+)", cmd)
            self.assertIsNotNone(m, f"no --max-time: {cmd}")
            self.assertGreaterEqual(int(m.group(1)), need, f"--max-time {m.group(1)} < {need:.0f} s: {cmd}")

    def test_a_stall_still_ends_it(self):
        for cmd in codeload_curls():
            limit = re.search(r"--speed-limit (\d+)", cmd)
            span = re.search(r"--speed-time (\d+)", cmd)
            self.assertTrue(limit and span, f"no stall bound: {cmd}")
            self.assertGreaterEqual(int(limit.group(1)), 1024, cmd)
            self.assertLessEqual(int(span.group(1)), 60, cmd)

    def test_a_failure_logs_bytes_and_time(self):
        for cmd in codeload_curls():
            self.assertIn("%{size_download}", cmd)
            self.assertIn("%{time_total}", cmd)

    def test_a_cut_download_is_a_failure_even_with_http_200(self):
        # curl -w '%{http_code}' says 200 for a download --max-time cut once headers arrived.
        text = NIGHTLY.read_text()
        for cmd in codeload_curls():
            tail = text[text.index(cmd) + len(cmd):][:400]
            self.assertIn("|| rc=$?", tail, cmd)
            self.assertIn('"$rc" = 0', tail, cmd)


if __name__ == "__main__":
    unittest.main()
