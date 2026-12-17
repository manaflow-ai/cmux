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

KitTestWaitsSayWhy, below, holds the whole kit to the same rule for every wall-clock wait (sleeps, deadlines, elapsed
times, one-minute time limits): wall-clock waits made `pr pipeline / ios` fail on PR after PR with a different set of
CmuxMobileKit tests each run, none related to the change (cmux#85902 job 153721774605: 12 tests across ClosedUnderYou,
QuickSlideStillPace, TerminalKeyboardTUIResize, AcpmuxListPages, WorkspaceSyncReplay, DaemonTerminalRetry,
ChiefBenchPressure and ChatMathScrollFrame). Such a test waits on the state it checks instead (`eventually`/`waitUntil`
with a hang guard, an AsyncStream, a fake clock the test moves and `advanceOnceAsleep`), and a time budget runs alone
(`CMUX_KIT_MEASURED_ALONE=1`, scripts/ci/ios_kit_measured_alone.py). The kit had many unmarked ones when it came:
tests/ios_kit_wall_clock_waits_baseline.json counts them per file, and it fails a file that has more than its count
(a new file: none). Removing one is always fine; lower the counts with
`python3 tests/test_ios_kit_live_test_sleeps.py --write-baseline`.
"""

from __future__ import annotations

import json
import re
import sys
import tempfile
import unittest
from pathlib import Path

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



# Every kit test (KitTestWaitsSayWhy): any wall-clock wait, held to a per-file baseline.
KIT_TESTS = "cmux-next-ios/CmuxMobileKit/Tests"
BASELINE = ROOT / "tests/ios_kit_wall_clock_waits_baseline.json"
WAIT = re.compile(
    r"\bTask\.sleep\s*\(|\bThread\.sleep\b|\busleep\s*\("  # sleeps
    r"|\b(?:ContinuousClock|SuspendingClock)\.now\s*[-+]"  # deadlines and elapsed times
    r"|\b(?:ContinuousClock|SuspendingClock)\.now\.advanced\s*\(by:"
    r"|\bDate\(\)\.(?:addingTimeInterval|timeIntervalSince)\b|\bDate\(timeIntervalSinceNow:"
    r"|\bDispatchTime\.now\(\)\s*\+"
    r"|\bRunLoop\.\w+\.run\s*\(\s*until:"
    r"|\.timeLimit\(\.minutes\(1\)\)"
)


def unmarked_waits(text: str) -> list[tuple[int, str]]:
    """(line number, line) for each wall-clock sleep or deadline with no `// test: <why>` on its line."""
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
        if stripped.startswith("//") or not WAIT.search(code_part(line)):
            continue
        if not MARKER.search(line):
            found.append((number, stripped))
    return found


def counts(root: Path = ROOT) -> dict[str, int]:
    """Unmarked waits per kit test file (relative path), files with none left out."""
    out = {}
    for path in sorted((root / KIT_TESTS).rglob("*.swift")):
        found = len(unmarked_waits(path.read_text(encoding="utf-8")))
        if found:
            out[str(path.relative_to(root))] = found
    return out


def over_baseline(now: dict[str, int], baseline: dict[str, int]) -> list[str]:
    return [f"{path}: {count} unmarked, {baseline.get(path, 0)} allowed" for path, count in sorted(now.items())
            if count > baseline.get(path, 0)]


class KitTestWaitsSayWhy(unittest.TestCase):
    def test_no_kit_test_file_has_more_unmarked_wall_clock_waits_than_its_baseline(self) -> None:
        self.assertTrue((ROOT / KIT_TESTS).is_dir(), f"{KIT_TESTS} moved")
        baseline = json.loads(BASELINE.read_text(encoding="utf-8"))
        over = over_baseline(counts(), baseline)
        lines = []
        for entry in over:
            path = entry.split(":", 1)[0]
            for number, line in unmarked_waits((ROOT / path).read_text(encoding="utf-8")):
                lines.append(f"  {path}:{number}: {line[:140]}")
        self.assertEqual(over, [], "wait on the state the test checks (eventually/waitUntil with a hang guard, an "
                         "AsyncStream, a fake clock and advanceOnceAsleep), run a time budget alone "
                         "(CMUX_KIT_MEASURED_ALONE=1), or say on the line why this one cannot fail under load: "
                         "`// test: <why>`\n" + "\n".join(over + lines))

    def test_the_matcher_finds_unmarked_waits_and_takes_marked_ones(self) -> None:
        sample = (
            "try await Task.sleep(for: .milliseconds(100))\n"
            "let end = ContinuousClock.now + .seconds(2)\n"
            "#expect(ContinuousClock.now - tapped < .seconds(5))\n"
            "let deadline = Date().addingTimeInterval(seconds)\n"
            "RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))\n"
            "@Test(.timeLimit(.minutes(1))) func f() {}\n"
            "let end = ContinuousClock.now + guard // test: a hang guard, not a time the work takes\n"
            "try await Task.sleep(for: .milliseconds(5)) // test: x\n"
            "// try await Task.sleep(for: .seconds(1)) in a comment\n"
            "/* Task.sleep(for: .seconds(1))\n   Thread.sleep(forTimeInterval: 1) */\n"
            "try await clock.sleep(for: .seconds(10))\n"
            "@Test(.timeLimit(.minutes(3))) func g() {}\n"
        )
        self.assertEqual([n for n, _ in unmarked_waits(sample)], [1, 2, 3, 4, 5, 6, 8])

    def test_a_file_over_its_count_fails_and_one_under_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / KIT_TESTS / "XTests"
            folder.mkdir(parents=True)
            (folder / "A.swift").write_text("try await Task.sleep(for: .seconds(1))\n" * 2, encoding="utf-8")
            (folder / "B.swift").write_text("try await Task.sleep(for: .seconds(1))\n", encoding="utf-8")
            now = counts(root)
            self.assertEqual(over_baseline(now, {f"{KIT_TESTS}/XTests/A.swift": 3}),
                             [f"{KIT_TESTS}/XTests/B.swift: 1 unmarked, 0 allowed"])



if __name__ == "__main__":
    if sys.argv[1:] == ["--write-baseline"]:
        BASELINE.write_text(json.dumps(counts(), indent=1, sort_keys=True) + "\n", encoding="utf-8")
        sys.exit(0)
    unittest.main()
