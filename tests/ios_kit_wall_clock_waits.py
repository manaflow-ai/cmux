#!/usr/bin/env python3
"""No new wall-clock sleep or deadline in the iPhone kit's tests unless its line says why.

test-category: guard why=wall-clock waits and deadlines made `pr pipeline / ios` fail on PR after PR with a different
set of CmuxMobileKit tests each run, none related to the change (cmux#85902 job 153721774605: 12 tests across
ClosedUnderYou, QuickSlideStillPace, TerminalKeyboardTUIResize, AcpmuxListPages, WorkspaceSyncReplay,
DaemonTerminalRetry, ChiefBenchPressure and ChatMathScrollFrame; cmux#85805 jobs 153653478660 and 153731607738)

The kit runs a few thousand tests in one simulator process, side by side, on a CI Mac that also runs other jobs. A
test that sleeps and then asserts, that polls until a wall-clock deadline, that asserts an elapsed time or that
gives itself a one-minute `.timeLimit` measures that Mac, not the code: the wait ends before the work it waits on got
its turn. Such a test waits on the state it checks instead (`eventually`/`waitUntil` with a hang guard, an
AsyncStream, a fake clock the test moves and `advanceOnceAsleep`), and a time budget runs alone
(`CMUX_KIT_MEASURED_ALONE=1`, scripts/ci/ios_kit_measured_alone.py).

A sleep or deadline that is still right says so on its line: `// test: <why>`, e.g. "a hang guard, not a time the
work is expected to take", the poll interval of a guarded wait, a window for something that must not happen. The
kit had many unmarked ones when this guard came: tests/ios_kit_wall_clock_waits_baseline.json counts them per file,
and this fails a file that has more than its count (a new file: none). Removing one is always fine; lower the count
with `python3 tests/ios_kit_wall_clock_waits.py --write-baseline`.

tests/test_ios_kit_live_test_sleeps.py runs these cases with its own (CmuxMobileLiveTests: every sleep marked), so
the guard rides that file's existing ci-guards step and registry entry.

    python3 tests/test_ios_kit_live_test_sleeps.py
"""

from __future__ import annotations

import json
import re
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KIT_TESTS = "cmux-next-ios/CmuxMobileKit/Tests"
BASELINE = Path(__file__).resolve().parent / "ios_kit_wall_clock_waits_baseline.json"
WAIT = re.compile(
    r"\bTask\.sleep\s*\(|\bThread\.sleep\b|\busleep\s*\("  # sleeps
    r"|\b(?:ContinuousClock|SuspendingClock)\.now\s*[-+]"  # deadlines and elapsed times
    r"|\b(?:ContinuousClock|SuspendingClock)\.now\.advanced\s*\(by:"
    r"|\bDate\(\)\.(?:addingTimeInterval|timeIntervalSince)\b|\bDate\(timeIntervalSinceNow:"
    r"|\bDispatchTime\.now\(\)\s*\+"
    r"|\bRunLoop\.\w+\.run\s*\(\s*until:"
    r"|\.timeLimit\(\.minutes\(1\)\)"
)
# `// test: ` and a reason of a few words.
MARKER = re.compile(r"//\s*test:\s*(?P<why>\S.{11,})$")


def code_part(line: str) -> str:
    """The line without a trailing `//` comment (string literals with `//` are rare enough in tests to ignore)."""
    index = line.find("//")
    return line if index < 0 else line[:index]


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
