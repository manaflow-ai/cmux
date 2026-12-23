#!/usr/bin/env python3
"""Validate SwiftPM execution evidence and preserve every discovered test."""

import argparse
import re
import sys
from pathlib import Path


ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
# The summary's symbol is ✔, ✘ or ━ in a terminal, an SF Symbol (Private Use plane) where those draw.
SWIFT_SUMMARY = re.compile(
    r"^\s*(?:[\u200b\ufeff]*[✔✘━\U00100000-\U0010FFFD]\s+)?Test run with (\d+) tests?"
    r"(?: in \d+ suites?)? (passed|failed) after .+\.$"
)
XCTEST_SUMMARY = re.compile(
    r"^\s*Executed (?P<tests>\d+) tests?, with "
    r"(?:(?P<skipped>\d+) tests? skipped and )?(?P<failures>\d+) failures?"
    r" \((?P<unexpected>\d+) unexpected\) in .+ seconds?\s*$"
)
XCTEST_COMPLETION = re.compile(
    r"^\s*Test Suite ['\"](?:All tests|Selected tests)['\"] (passed|failed) at .+$"
)
# Swift Testing names each test it skips (a disabled trait, or its suite's), and the suite whose own trait
# skipped it ("➜ Suite SidebarMultiViewHomeTests skipped: "the drag tests need a display""; with no comment,
# "skipped."). Its run summary still counts skipped tests ("Test run with 2 tests in 1 suite passed"), so a run
# of skips reads as a pass. The line starts with its skip symbol: ➜ or ↷ in a terminal, ✘ in older releases
# (after a zero-width space), an SF Symbol (Private Use plane) where those draw. A custom display name may have
# spaces ("➜ Suite "Food truck tests" skipped: ...").
SKIP_SYMBOL = "[\u200b\ufeff]*[➜↷✘\U00100000-\U0010FFFD]"
# A ✘ line also reports issues ("✘ Test a() recorded an issue at F.swift:3:5: ... skipped"): no skip names
# an issue, and a name never ends in a colon.
# A test or suite that cancelled itself (Test.cancel(), "was cancelled") did not run either, and its run
# summary passes too.
SWIFT_SKIPPED_TEST = re.compile(r"^\s*" + SKIP_SYMBOL
                                + r" Test (?P<name>(?:(?! recorded an issue).)+?)(?<!:)"
                                + r" (?:skipped|was cancelled)(?:(?::| after [^:]*?:) (?P<reason>.+?)| after .+?)?\.?\s*$")
SWIFT_SKIPPED_SUITE = re.compile(r"^\s*" + SKIP_SYMBOL
                                 + r" Suite (?P<name>.+?) (?:skipped|was cancelled)(?:(?::| after [^:]*?:) (?P<reason>.+?)| after .+?)?\.?\s*$")

# A test process that stops partway can still exit 0: the runner's async main calls exit(0) when a test stops the
# main run loop, and `swift test` then reports success for tests that never finished (2026-12-22, cmux#87856: the
# 109-test second process of a package ended after 60, behind the first process's passing summary). So every run a
# log starts needs its own end line. These match anywhere in a line, behind a reporter symbol, because a test that
# printed text with no newline leaves the next reporter line stuck to it; XCTest's lines have no symbol.
REPORTER = "(?:^\\s*|[\u200b\ufeff]*[◇✔✘━\U00100000-\U0010FFFD]\\s+)"
RUN_LINES = (
    ("Swift Testing", re.compile(REPORTER + r"Test run started\.\s*$"),
     re.compile(REPORTER + r"Test run with \d+ tests?(?: in \d+ suites?)? (?:passed|failed) after ")),
    ("XCTest", re.compile(r"Test Suite ['\"](?:All tests|Selected tests)['\"] started at "),
     re.compile(r"Test Suite ['\"](?:All tests|Selected tests)['\"] (?:passed|failed) at ")),
)
TEST_STARTED = re.compile(r"(?:" + REPORTER + r"Test (?!run |case )(?P<swift>.+) started\.|Test Case '(?P<xctest>.+)' started.*)\s*$")
TEST_ENDED = re.compile(r"^(?: with \d+ test cases?)? (?:passed|failed|skipped|was cancelled)\b")
OPEN_TESTS_NAMED = 10


def skip_report(output: str) -> tuple[int, int, list[str]]:
    """(tests that ran, tests skipped, the skipped suites and the skipped tests by reason). A failed run raises,
    as in execution_count; a completed run with no test run and none skipped too. One whose every test skipped
    (Swift Testing or XCTest) is ran 0. A Swift Testing test counts once whether its own trait or its suite's
    skipped it."""
    swift_count, xctest_ran, xctest_skipped = run_counts(output)
    swift_skipped = 0
    reasons: list[str] = []
    test_reasons: dict[str, int] = {}
    for line in ANSI.sub("", output).splitlines():
        suite = SWIFT_SKIPPED_SUITE.fullmatch(line)
        if suite:
            reasons.append(f"suite {suite['name']}: {suite['reason'] or 'no reason given'}")
            continue
        test = SWIFT_SKIPPED_TEST.fullmatch(line)
        if test:
            swift_skipped += 1
            test_reasons[test["reason"] or "no reason given"] = test_reasons.get(test["reason"] or "no reason given", 0) + 1
            continue
    reasons += [f"{count} test{'s' if count != 1 else ''}: {reason}" for reason, count in test_reasons.items()]
    if xctest_skipped:
        reasons.append(f"{xctest_skipped} XCTest test{'s' if xctest_skipped != 1 else ''}")
    # Swift Testing's summary counted its skipped tests as run
    ran = max(0, swift_count - swift_skipped) + xctest_ran
    skipped = swift_skipped + xctest_skipped
    if not ran and not skipped:
        raise ValueError("no completed nonzero Swift test execution was recorded")
    return ran, skipped, reasons


def execution_count(output: str) -> int:
    swift_count, xctest_count, _ = run_counts(output)
    count = swift_count + xctest_count
    if not count:
        raise ValueError("no completed nonzero Swift test execution was recorded")
    return count


def unfinished_tests(lines: list[str]) -> list[str]:
    """The tests that started and have no result line, oldest first."""
    open_tests: list[str] = []
    for line in lines:
        started = TEST_STARTED.search(line)
        if started:
            open_tests.append(started["swift"] or started["xctest"])
            continue
        for name in open_tests:
            _, found, rest = line.partition(f"Test {name}")
            if not found:
                _, found, rest = line.partition(f"Test Case '{name}'")
            if found and TEST_ENDED.match(rest):
                open_tests.remove(name)
                break
    return open_tests


def require_finished_runs(lines: list[str]) -> None:
    """Raise when a run started and never ended. Runs are counted, not paired by position, so the processes of one log
    may follow each other or interleave. An end line whose start is missing (a log that keeps only summaries) never
    makes up for a later run that did not end. A retry is judged on its own log: the lanes overwrite it per attempt."""
    for library, start, end in RUN_LINES:
        started = finished = running = 0
        for line in lines:
            if end.search(line):
                finished += 1
                running = max(0, running - 1)
            if start.search(line):
                started += 1
                running += 1
        if running:
            open_tests = unfinished_tests(lines)
            named = ", ".join(open_tests[:OPEN_TESTS_NAMED])
            more = f" and {len(open_tests) - OPEN_TESTS_NAMED} more" if len(open_tests) > OPEN_TESTS_NAMED else ""
            ended = finished or "none (no completed nonzero Swift test execution was recorded)"
            raise ValueError(
                f"{library} started {started} test run{'s' if started != 1 else ''} and finished {ended}: a test process"
                f" ended partway, and its exit status 0 does not mean its tests ran. Started and never finished:"
                f" {named or 'no test'}{more}")


def run_counts(output: str) -> tuple[int, int, int]:
    """(Swift Testing's summary count, XCTest tests run, XCTest tests skipped) of a log; raises on a failed run and on
    one that never finished. XCTest counts only the summary following the overall completion."""
    swift_count = xctest_count = xctest_skipped = 0
    xctest_completed = False
    lines = ANSI.sub("", output).splitlines()
    for line in lines:
        swift = SWIFT_SUMMARY.fullmatch(line)
        if swift:
            if swift[2] == "failed":
                raise ValueError("Swift Testing reported a failed test run")
            swift_count = max(swift_count, int(swift[1]))
        completion = XCTEST_COMPLETION.fullmatch(line)
        if completion:
            if completion[1] == "failed":
                raise ValueError("XCTest reported a failed test run")
            xctest_completed = True
            continue
        xctest = XCTEST_SUMMARY.fullmatch(line)
        if xctest:
            if int(xctest["failures"]) or int(xctest["unexpected"]):
                raise ValueError("XCTest reported test failures")
            # Child-suite summaries can precede a crashed/incomplete run.
            # Count only the summary following the overall completion.
            if xctest_completed:
                executed = int(xctest["tests"]) - int(xctest["skipped"] or 0)
                if executed > xctest_count or (executed == xctest_count and not xctest_count):
                    xctest_count, xctest_skipped = executed, max(xctest_skipped, int(xctest["skipped"] or 0))
            xctest_completed = False
        elif line.strip():
            xctest_completed = False
    require_finished_runs(lines)
    return swift_count, xctest_count, xctest_skipped


def discovery_filters(output: str) -> list[str]:
    filters = set()
    for line in output.splitlines():
        identifier = line.strip()
        if not identifier:
            continue
        if not re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*\..+", identifier):
            raise ValueError(f"unrecognized Swift test discovery record: {identifier!r}")
        if "/" in identifier:
            suite, _ = identifier.split("/", 1)
            filters.add("^" + re.escape(suite) + "/")
        else:
            # A top-level @Test has no suite separator. It still must run.
            # Swift Testing may append a source-location component when
            # matching filters, even though `swift test list` omits it.
            filters.add("^" + re.escape(identifier) + "($|/)")
    if not filters:
        raise ValueError("no Swift tests discovered")
    return sorted(filters)


def require_discovery_filters(output: str, requested: list[str]) -> None:
    discovery_filters(output)
    identifiers = [line.strip() for line in output.splitlines() if line.strip()]
    for requested_filter in requested:
        if not any(re.search(requested_filter, identifier) for identifier in identifiers):
            raise ValueError(f"no discovered test matches {requested_filter!r}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--log", type=Path)
    source.add_argument("--list-filters", type=Path)
    parser.add_argument("--require-filter", action="append", default=[])
    parser.add_argument("--skip-report", type=Path,
                        help="with --log: write 'RAN SKIPPED', then the skipped suites and the skips by reason")
    args = parser.parse_args()
    try:
        if args.log:
            output = args.log.read_text(encoding="utf-8", errors="replace")
            if args.skip_report:
                # a run whose every test skipped passes here; the caller reads ran 0 and calls it skipped
                ran, skipped, reasons = skip_report(output)
                args.skip_report.write_text("\n".join([f"{ran} {skipped}", *reasons]) + "\n", encoding="utf-8")
                print(ran)
            else:
                print(execution_count(output))
        else:
            output = args.list_filters.read_text(encoding="utf-8")
            require_discovery_filters(output, args.require_filter)
            print("\n".join(discovery_filters(output)))
    except (OSError, ValueError) as error:
        print(f"Swift test execution guard: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
