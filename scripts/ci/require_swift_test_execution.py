#!/usr/bin/env python3
"""Validate SwiftPM execution evidence and preserve every discovered test."""

import argparse
import re
import sys
from collections import Counter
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


# "◇ Suite X started." / "◇ Test a() started." ("◇ Test case passing 1 argument ... started." is a test that runs
# too; "◇ Test run started." is the run's own line), and "✔ Suite X passed after ...".
SWIFT_STARTED = re.compile(r"^\s*[^\sA-Za-z]+ (?P<kind>Suite|Test) (?P<name>(?!run started).+?) started\.\s*$")
SWIFT_SUITE_DONE = re.compile(r"^\s*[^\sA-Za-z]+ Suite (?P<name>.+?) (?:passed|failed) after .+$")
# The words package-test-lane.sh knows a display trait by: "the drag tests need a display", "run on a GUI host".
# Whole words: "the style guide" and "a GUID" name no display.
DISPLAY_REASON = re.compile(r"\b(?:displays?|screens?|GUI)\b", re.IGNORECASE)


def suites_not_run(output: str) -> tuple[list[str], list[str]]:
    """(suites that only a display kept from running, suites another trait kept from running) of a --no-parallel
    log: a suite its own trait skipped, or one that started, started no test and skipped at least one."""
    display: dict[str, None] = {}
    other: dict[str, None] = {}
    started: list[dict] = []

    def not_run(name: str, reasons: list[str]) -> None:
        (display if all(DISPLAY_REASON.search(reason) for reason in reasons) else other)[name] = None

    for line in ANSI.sub("", output).splitlines():
        if skipped := SWIFT_SKIPPED_SUITE.fullmatch(line):
            not_run(skipped["name"], [skipped["reason"] or ""])
        elif skipped := SWIFT_SKIPPED_TEST.fullmatch(line):
            if started:
                started[-1]["skips"].append(skipped["reason"] or "")
        elif start := SWIFT_STARTED.fullmatch(line):
            if start["kind"] == "Suite":
                started.append({"name": start["name"], "ran": False, "skips": []})
            for suite in started if start["kind"] == "Test" else ():
                suite["ran"] = True
        elif done := SWIFT_SUITE_DONE.fullmatch(line):
            for at in range(len(started) - 1, -1, -1):
                if started[at]["name"] == done["name"]:
                    suite = started.pop(at)
                    if suite["skips"] and not suite["ran"]:
                        not_run(suite["name"], suite["skips"])
                    break
    return list(display), [name for name in other if name not in display]


def not_run_lines(output: str) -> list[str]:
    """One line per kind of suite that did not run, for a job's summary and title: 'not run: 2 display suites (A, B)'."""
    display, other = suites_not_run(output)
    return [f"not run: {len(names)} {kind}suite{'' if len(names) == 1 else 's'} ({', '.join(names)}); {why}"
            for names, kind, why in (
                (display, "display ", "nothing here says they pass: each needs a display, which the full suite has"),
                (other, "", "nothing here says they pass: their own traits skipped every test")) if names]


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


def require_priority_discovery(output: str, priority_filter: str, skip_filter: str) -> list[str]:
    """Require every selected suite to exist, accounting for the isolated-suite skip."""
    discovery_filters(output)
    names = r"([A-Za-z_][A-Za-z_0-9]*(?:\|[A-Za-z_][A-Za-z_0-9]*)*)"
    match = (re.fullmatch(r"\[\./\]\(" + names + r"\)\[\./\]", priority_filter)
             or re.fullmatch(r"\.\*\(" + names + r"\)\\\.", priority_filter))
    if not match:
        raise ValueError("unrecognized changed-suite filter")
    identifiers = [line.strip() for line in output.splitlines() if line.strip()]
    selected = re.compile(priority_filter)
    excluded = re.compile(skip_filter) if skip_filter else None
    rows = []
    active = 0
    for name in dict.fromkeys(match[1].split("|")):
        boundary = re.compile(r"[./]" + re.escape(name) + r"[./]")
        found = [identifier for identifier in identifiers if boundary.search(identifier)]
        if not found:
            raise ValueError(f"no discovered test matches suite {name!r}")
        eligible = [identifier for identifier in found if not excluded or not excluded.search(identifier)]
        if not eligible:
            rows.append(f"{name}: deferred (isolated suite)")
            continue
        if any(not selected.search(identifier) for identifier in eligible):
            raise ValueError(f"changed-suite filter does not select every eligible test in {name!r}")
        active += len(eligible)
        rows.append(f"{name}: {len(eligible)} discovered eligible test(s)")
    if not active:
        raise ValueError("no eligible changed-suite tests after isolated-suite exclusions")
    return rows

def require_selected_inventory(full: str, selected: str, targets: list[str]) -> None:
    """Require exactly the full inventory's tests in the selected test modules."""
    requested = set(targets)
    if (not requested or len(requested) != len(targets)
            or any(not re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*", target) for target in targets)):
        raise ValueError("selected target names must be distinct Swift module identifiers")
    discovery_filters(full)
    discovery_filters(selected)
    full_ids = Counter(line.strip() for line in full.splitlines() if line.strip())
    selected_ids = Counter(line.strip() for line in selected.splitlines() if line.strip())
    available = {identifier.split(".", 1)[0] for identifier in full_ids}
    if requested - available:
        raise ValueError(f"no full-inventory tests for selected targets: {', '.join(sorted(requested - available))}")
    expected = Counter({identifier: count for identifier, count in full_ids.items()
                        if identifier.split(".", 1)[0] in requested})
    missing, extra = expected - selected_ids, selected_ids - expected
    if missing or extra:
        raise ValueError(f"selected test inventory mismatch: missing {sum(missing.values())} "
                         f"({', '.join(sorted(missing)[:3])}); unexpected {sum(extra.values())} "
                         f"({', '.join(sorted(extra)[:3])})")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--log", type=Path)
    source.add_argument("--list-filters", type=Path)
    parser.add_argument("--require-filter", action="append", default=[])
    parser.add_argument("--require-priority-filter", help="with --list-filters: require every selected suite")
    parser.add_argument("--exclude-priority-filter", default="", help="the execution lane's isolated-suite skip")
    parser.add_argument("--require-executed", action="store_true",
                        help="with --log: require at least one completed, non-skipped test")
    parser.add_argument("--not-run-report", type=Path,
                        help="with --require-executed: write one 'not run: ...' line per kind of suite that did not run; "
                             "a run that only a display kept from running is then no failure (a pull request cannot "
                             "give its job a display), and the line is what says so")
    parser.add_argument("--skip-report", type=Path,
                        help="with --log: write 'RAN SKIPPED', then the skipped suites and the skips by reason")
    parser.add_argument("--full-discovery", type=Path,
                        help="with --list-filters: full-package discovery for selected-product parity")
    parser.add_argument("--selected-target", action="append", default=[],
                        help="with --full-discovery: expected Swift test module, repeatable")
    args = parser.parse_args()
    if bool(args.full_discovery) != bool(args.selected_target) or (args.full_discovery and not args.list_filters):
        parser.error("--full-discovery and --selected-target require each other and --list-filters")
    try:
        if args.log:
            output = args.log.read_text(encoding="utf-8", errors="replace")
            if args.skip_report or args.require_executed:
                ran, skipped, reasons = skip_report(output)
                if args.skip_report:
                    args.skip_report.write_text("\n".join([f"{ran} {skipped}", *reasons]) + "\n", encoding="utf-8")
                if args.not_run_report:
                    lines = not_run_lines(output)
                    args.not_run_report.write_text("".join(line + "\n" for line in lines), encoding="utf-8")
                    display, other = suites_not_run(output)
                    if not ran and display and not other:
                        print(ran)
                        return 0
                if args.require_executed and not ran:
                    raise ValueError(f"required tests did not run: all {skipped} tests skipped")
                print(ran)
            else:
                print(execution_count(output))
        else:
            output = args.list_filters.read_text(encoding="utf-8")
            if args.require_priority_filter is not None:
                print("\n".join(require_priority_discovery(
                    output, args.require_priority_filter, args.exclude_priority_filter)))
            else:
                require_discovery_filters(output, args.require_filter)
                if args.full_discovery:
                    require_selected_inventory(args.full_discovery.read_text(encoding="utf-8"),
                                               output, args.selected_target)
                print("\n".join(discovery_filters(output)))
    except (OSError, ValueError) as error:
        print(f"Swift test execution guard: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
