#!/usr/bin/env python3
"""Every sleep in the iPhone kit's live tests says why it is there.

test-category: guard why=wall-clock waits made CmuxMobileLiveTests fail at random under load (T38: 0, 8 and 57
issues at dc618ee9, b2879218 and 026bbd1a, the same tests); a new sleep must name the reason it is not one of those

The kit runs about a thousand CmuxMobileLiveTests in one process, beside the rest of a busy Mac's work. A test that
sleeps and then asserts, or polls a fixed number of times or until a wall-clock deadline, measures that Mac: the
fixed-attempt waits of the terminal suites ran out while the session was still working, and the self-recovery
suite asserted reattach times on the wall clock. They wait on events now (WaitUntil.swift, AwakeDeadline.swift) or
run on a clock the test moves (LinkTestClock, SessionClockDriver.swift).

A sleep that is still right says so on its line: `// test: <why>`, e.g. the poll interval of a watchdog wait, a
window for a request that must not come (load only shortens it), a fake peer that never answers, a bench's pace.
This fails a `Task.sleep`, `Thread.sleep` or `usleep` in cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileLiveTests/
without one.

    python3 tests/test_ios_kit_live_test_sleeps.py

It also runs KitTestWaitsSayWhy (tests/ios_kit_wall_clock_waits.py): no new unmarked wall-clock wait in any kit test.
"""

from __future__ import annotations

import re
import tempfile
import unittest
from pathlib import Path

from ios_kit_wall_clock_waits import KitTestWaitsSayWhy  # noqa: F401  (unittest.main runs its cases here too)

ROOT = Path(__file__).resolve().parents[1]
LIVE_TESTS = ROOT / "cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileLiveTests"
SLEEP = re.compile(r"\bTask\.sleep\s*\(|\bThread\.sleep\b|\busleep\s*\(")
# `// test: ` and a reason of a few words.
MARKER = re.compile(r"//\s*test:\s*(?P<why>\S.{11,})$")


def code_part(line: str) -> str:
    """The line without a trailing `//` comment (string literals with `//` are rare enough in tests to ignore)."""
    index = line.find("//")
    return line if index < 0 else line[:index]


def unmarked_sleeps(text: str) -> list[tuple[int, str]]:
    """(line number, line) for each sleep that has no `// test: <why>` on its line."""
    found = []
    in_block_comment = False
    for number, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if in_block_comment:
            in_block_comment = "*/" not in stripped
            continue
        if stripped.startswith("/*"):
            in_block_comment = "*/" not in stripped
            continue
        if stripped.startswith("//") or not SLEEP.search(code_part(line)):
            continue
        if not MARKER.search(line):
            found.append((number, stripped))
    return found


class LiveTestSleepsSayWhy(unittest.TestCase):
    def test_every_sleep_in_the_live_tests_says_why(self) -> None:
        files = sorted(LIVE_TESTS.rglob("*.swift"))
        self.assertGreater(len(files), 100, f"found {len(files)} Swift files under {LIVE_TESTS}; the path moved")
        missing = []
        for path in files:
            for number, line in unmarked_sleeps(path.read_text(encoding="utf-8")):
                missing.append(f"{path.relative_to(ROOT)}:{number}: {line[:140]}")
        self.assertEqual(missing, [], "wait on the event instead (waitUntil in WaitUntil.swift, an AsyncStream, a "
                         "LinkTestClock the test moves), or say on the line why this sleep cannot make the test "
                         "fail under load: `// test: <why>`\n" + "\n".join(missing))

    def test_the_matcher_finds_an_unmarked_sleep_and_takes_a_marked_one(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "Sample.swift"
            sample.write_text(
                "try await Task.sleep(for: .milliseconds(100))\n"
                "Thread.sleep(forTimeInterval: 0.1)\n"
                "usleep(1000)\n"
                "try await Task.sleep(for: .milliseconds(5)) // test: the poll interval of a watchdog wait\n"
                "try await Task.sleep(for: .milliseconds(5)) // test: x\n"
                "// try await Task.sleep(for: .seconds(1)) in a comment\n"
                "/* Task.sleep(for: .seconds(1))\n   Thread.sleep(forTimeInterval: 1) */\n"
                "let s = \"no sleep here\"\n",
                encoding="utf-8",
            )
            self.assertEqual([n for n, _ in unmarked_sleeps(sample.read_text(encoding="utf-8"))], [1, 2, 3, 5])


if __name__ == "__main__":
    unittest.main()
