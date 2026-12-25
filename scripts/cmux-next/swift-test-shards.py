#!/usr/bin/env python3
"""Run the CmuxNext broad Swift test pass as several test processes at once, split by target and suite.

One `swift test` process ran every selected suite: about 6,300 tests started at once and queued on its one main
thread, and the windows its tests left open piled up (3 -> 428 over run 40705037968's pass), so each Core Animation
commit walked more of them and throughput fell from about 2,000 to about 100 tests a minute. The pass hit its
1,500 s limit with 466 tests unfinished. Several processes give each its own main thread and its own windows.

`plan` splits the selected targets into shards: a target is one unit, and a target holding more than its share of
the pass is split by suite-name prefix, each level ending in a negated class so every suite falls in exactly one
shard. Units are packed longest first into about twice as many shards as run at once, by seconds: what
swift-test-suite-seconds.json measured for a slow suite, else its tests at SECONDS_PER_TEST. `run` runs the
shards through swift-test-with-hang-sampler.sh, at most `width` at a time (from the runner's cores and memory),
each with the same skips, prints each shard's log as one group when it ends, and fails when any shard failed.
A suite that hangs or crashes its process is named, and its shard goes on without it. The suites a shard never got
to, whatever ended it, are counted and named in one red of their own (`never_ran`).
A shard that would start with less than SHARD_FLOOR_SECONDS left before the deadline is written to `--spill`
instead, and `spilled` runs those in the next step, with a deadline of their own.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

TEST_TARGET = re.compile(r'\.testTarget\(\s*name:\s*"([A-Za-z0-9_]+)"')
SUITE = re.compile(r"^(?:@\w+(?:\([^\n]*?\))?(?:[ \t]+|\n))*(?:(?:public|package|internal|private|fileprivate|final|open|nonisolated)[ \t]+)*"
                   r"(?:struct|class|enum|actor|extension)[ \t]+([A-Za-z_][A-Za-z0-9_]*)", re.M)
TEST = re.compile(r"@Test\b|\bfunc test[A-Z0-9_]\w*\(")
FUNC = re.compile(r"\bfunc[ \t]+([A-Za-z_][A-Za-z0-9_]*)")
# The name a suite or a free test function shows in the log when it has a display name.
TITLE = re.compile(r'@Suite\(\s*"((?:[^"\\\n]|\\.)*)"')
FREE_TITLE = re.compile(r'@Test\(\s*"((?:[^"\\\n]|\\.)*)"')
# Code this debug test build leaves out: a bench or a Release-only check.
NOT_BUILT = re.compile(r"#if (?:!DEBUG|CMUX_)")
# A whole-line comment: a doc comment that names `@Test(arguments:)` (SessionFixtureSize.swift) declares no test.
COMMENT_LINE = re.compile(r"^[ \t]*//[^\n]*", re.M)
# Memory one test process takes at its peak (the whole test bundle, AppKit and WebKit loaded): it bounds the width.
PROCESS_GB = 4
# Suite families that run in own shards, never packed beside other suites: (target, suite-name prefix). The Cloud
# suites drive brokers and daemons under 30-60 s deadlines; packed with CmuxNextAppTests' Cl/I/Sw suites and five
# other targets, three of them sat 300 s until the stuck watchdog ended the shard (#26809, run 40723548016, shard 4),
# and the same three pass alone (cmux-ci 67ca029f and f020c796). Cloud later grew to 282 tests and its one own
# process deadlocked before printing a test, so a large own family is split across own processes below.
OWN_SHARDS = (("CmuxNextAppTests", "Cloud"),)
# A process costs seconds to start (the whole test bundle loads), so a shard holds at least this many tests.
MIN_SHARD_TESTS = 150
# Shards to split the selected targets into at the least: about 700 tests each for all targets, the size that ran
# without the window pile-up in run 40874507839 (14 packed shards and the Cloud one).
SHARDS = 14
# Seconds a full run took in each suite of 10 s or more ("Target.Suite"), read from its log by `seconds`. By test count
# alone a shard of about 1,900 tests took from 4 to 27 minutes (job 5a00a5b22e93, 2026-12-24): seven suites, 40 tests,
# were 2,200 of the pass's 6,000 s, and the two shards that got most of them ran out of time with tests unfinished.
SUITE_SECONDS = Path(__file__).with_name("swift-test-suite-seconds.json")
# What a test of any other suite took in that run, on average (3,267 suites).
SECONDS_PER_TEST = 0.1
# A shard holds at most this many times the mean test count, however little time its tests take: a process's windows
# pile up over its run (see above).
TESTS_OVER_MEAN = 1.25


def test_targets(package: Path) -> list[str]:
    return sorted(set(TEST_TARGET.findall(package.read_text(encoding="utf-8"))))


def source_code(path: Path) -> str:
    """A Swift source with its whole-line comments emptied (the lines stay): what a test or a suite is read from."""
    return COMMENT_LINE.sub("", path.read_text(encoding="utf-8", errors="replace"))


def suite_counts(target_dir: Path) -> dict[str, int]:
    """Tests per top-level suite name in a target's sources (a suite split over extensions counts once)."""
    counts: dict[str, int] = {}
    for path in sorted(target_dir.rglob("*.swift")):
        text = source_code(path)
        starts = [(m.start(), m.group(1)) for m in SUITE.finditer(text)]
        # A free @Test function before any suite (AgentPageOpsBtwTests.swift) is named Target.function().
        head = text[:starts[0][0]] if starts else text
        for m in TEST.finditer(head):
            if func := FUNC.search(head, m.start()):
                counts[func.group(1)] = counts.get(func.group(1), 0) + 1
        for i, (at, name) in enumerate(starts):
            body = text[at:starts[i + 1][0] if i + 1 < len(starts) else len(text)]
            if n := len(TEST.findall(body)):
                counts[name] = counts.get(name, 0) + n
    return counts


def built_here(text: str) -> str:
    """The source without the blocks this build leaves out (NOT_BUILT, up to their own #else or #endif)."""
    kept, depth = [], 0
    for line in text.splitlines(keepends=True):
        if depth:
            if line.startswith("#if"):
                depth += 1
            elif line.startswith("#endif") or (depth == 1 and line.startswith("#else")):
                depth -= 1
        elif NOT_BUILT.match(line):
            depth = 1
        else:
            kept.append(line)
    return "".join(kept)


def suites_to_run(target_dir: Path) -> dict[str, str]:
    """Every top-level suite and free test function of a target that this build compiles, with the name the log prints for
    it. `suite_counts` balances the shards and may credit a free @Test to the type above it; this list may not."""
    names: dict[str, str] = {}
    for path in sorted(target_dir.rglob("*.swift")):
        text = built_here(source_code(path))
        starts = list(SUITE.finditer(text))
        for m in TEST.finditer(text):
            line = text.rfind("\n", 0, m.start()) + 1
            suite = next((s for s in reversed(starts) if s.end() <= m.start()), None)
            if text[line] in " \t" or (suite and suite.end() > line):
                if suite:  # none: a type whose attributes SUITE does not read; its name is not known
                    shown = TITLE.search(suite.group(0))
                    names[suite.group(1)] = shown.group(1) if shown else names.get(suite.group(1), suite.group(1))
            elif m.group(0) == "@Test" and (func := FUNC.search(text, m.start())):  # not a helper `func testHub()`
                shown = FREE_TITLE.match(text, m.start())
                names[func.group(1)] = shown.group(1) if shown else func.group(1)
    return names


def suite_sizes(target: str, counts: dict[str, int], measured: dict[str, float]) -> dict[str, tuple[float, int]]:
    """Each suite's (seconds, tests): the measured seconds, else its tests at SECONDS_PER_TEST."""
    return {name: (measured.get(f"{target}.{name}", n * SECONDS_PER_TEST), n) for name, n in counts.items()}


def total_size(sizes) -> tuple[float, int]:
    sizes = list(sizes)
    return sum(s for s, _ in sizes), sum(n for _, n in sizes)


def prefix_units(sizes: dict[str, tuple[float, int]], share: float, most: float,
                 prefix: str = "") -> list[tuple[str, tuple[float, int]]]:
    """Regex fragments over suite-name prefixes, each at most about `share` seconds and `most` tests where a longer
    prefix can split it. Each level lists one fragment per next character the names use, then a negated class of those
    characters, so every suite (any first character, or a name that ends at the prefix) falls in exactly one fragment."""
    names = {n: size for n, size in sizes.items() if n.startswith(prefix)}
    seconds, tests = total_size(names.values())
    longer = [n for n in names if len(n) > len(prefix)]
    # No depth cap: a family that shares a long prefix (CmuxNextAgentPaneTests' AgentPane*, 489 of its 737 tests
    # under a 4-character cap) still splits; it stops where one suite holds the rest.
    if (seconds <= share and tests <= most) or not longer:
        return [(re.escape(prefix), (seconds, tests))]
    chars = sorted({n[len(prefix)] for n in longer})
    units: list[tuple[str, tuple[float, int]]] = []
    for c in chars:
        units += prefix_units(names, share, most, prefix + c)
    units.append((re.escape(prefix) + "[^" + "".join(re.escape(c) for c in chars) + "]",
                  names.get(prefix, (0.0, 0))))
    return units


def pack_units(units: list[tuple[str, tuple[float, int]]], bins: int, most: float) -> list[dict]:
    """Pack indivisible suite-prefix units into bins of about equal seconds, of at most `most` tests where one has room."""
    packed: list[dict] = [{"units": [], "seconds": 0.0, "tests": 0} for _ in range(min(bins, len(units)) or 1)]
    for unit, (seconds, tests) in sorted(units, key=lambda u: (-u[1][0], -u[1][1])):
        room = [b for b in packed if b["tests"] + tests <= most] or packed
        lightest = min(room, key=lambda b: (b["seconds"], b["tests"]))
        lightest["units"].append(unit)
        lightest["seconds"] += seconds
        lightest["tests"] += tests
    return packed


def plan(tests_root: Path, package: Path, selected: str, shards: int, exclude: set[str] = frozenset(),
         measured: dict[str, float] | None = None) -> list[dict]:
    """The shards, longest first. `measured`: seconds per "Target.Suite" (default: SUITE_SECONDS)."""
    if measured is None:
        measured = json.loads(SUITE_SECONDS.read_text(encoding="utf-8"))
    targets = [t for t in test_targets(package) if t not in exclude]
    if selected.strip() != "all":
        wanted = set(selected.split())
        targets = [t for t in targets if t in wanted]
    counts = {t: suite_counts(tests_root / t) for t in targets}
    sizes = {t: suite_sizes(t, counts[t], measured) for t in targets}

    def shard(packed: dict, pattern: str, skip: list[str]) -> dict:
        return {"filter": pattern, "tests": packed["tests"], "seconds": round(packed["seconds"]), "skip": skip}

    own: list[dict] = []
    for target, prefix in OWN_SHARDS:
        if target not in sizes:
            continue
        family = {n: sizes[target].pop(n) for n in list(sizes[target]) if n.startswith(prefix)}
        if family:
            seconds, tests = total_size(family.values())
            own_count = max(1, (tests + MIN_SHARD_TESTS - 1) // MIN_SHARD_TESTS)
            most = TESTS_OVER_MEAN * tests / own_count
            for packed in pack_units(prefix_units(family, seconds / own_count, most, prefix), own_count, most):
                own.append(shard(packed, rf"^({re.escape(target)}\.(?:{'|'.join(sorted(packed['units']))}))", []))
    # Every other shard skips the families, whose names its prefix fragments could also match.
    skip = [rf"{re.escape(t)}\.{re.escape(p)}" for t, p in OWN_SHARDS if t in sizes]
    seconds, tests = total_size(size for t in targets for size in sizes[t].values())
    shards = max(1, min(shards, tests // MIN_SHARD_TESTS))
    share, most = max(seconds / shards, 1), max(TESTS_OVER_MEAN * tests / shards, 1)
    units: list[tuple[str, tuple[float, int]]] = []
    for target in targets:
        of_target = total_size(sizes[target].values())
        if of_target[0] <= share and of_target[1] <= most:
            units.append((rf"{re.escape(target)}\.", of_target))
        else:
            units += [(rf"{re.escape(target)}\.{frag}", size) for frag, size in prefix_units(sizes[target], share, most)]
    packed = [shard(b, "^(" + "|".join(sorted(b["units"])) + ")", skip)
              for b in pack_units(units, shards, most) if b["units"]]
    out = sorted(packed + own, key=lambda s: -s["seconds"])
    to_run = {t: suites_to_run(tests_root / t) for t in targets}
    for index, one in enumerate(out, 1):
        one["name"] = f"shard {index}"
        chosen: dict[str, list[str]] = {}
        for target in targets:
            for name in counts[target]:
                if re.search(one["filter"], f"{target}.{name}/"):
                    chosen.setdefault(name, []).append(target)
        # What never_ran compares the log with: each suite the filter selects, and the name the log prints for it.
        one["suites"] = {f"{t}.{name}": shown for t in targets for name, shown in to_run[t].items()
                         if re.search(one["filter"], f"{t}.{name}/")}
        # A suite's line in the log names no target: after_cut reads here which names stand for two suites.
        if twice := {name: where for name, where in chosen.items() if len(where) > 1}:
            one["twice"] = twice
    return out


# A finished test's line, and the lines around a shard's log that name its filter.
FINISHED = re.compile(r"^[✔✘] Test ([A-Za-z_]\w*)\(.*?\).*? (?:passed|failed) after ([0-9.]+) seconds")
STARTED_SHARD = re.compile(r"^started (shard \d+(?: after \w+)*) \(.*?\): (.*)$")
SHARD_LOG = re.compile(r"^::group::(shard \d+(?: after \w+)*): ")


def seconds_from_log(tests_root: Path, package: Path, log: str) -> dict[str, int]:
    """Seconds per "Target.Suite" of 10 s or more in a pass's LOG. A test's line names no suite, so its suite is the one
    that declares it, among those the shard's filter selects."""
    declared: dict[str, set[str]] = {}
    for target in test_targets(package):
        for path in sorted((tests_root / target).rglob("*.swift")):
            text = source_code(path)
            starts = [(m.start(), m.group(1)) for m in SUITE.finditer(text)]
            for i, (at, name) in enumerate(starts):
                body = text[at:starts[i + 1][0] if i + 1 < len(starts) else len(text)]
                for m in TEST.finditer(body):
                    if func := FUNC.search(body, m.start()):
                        declared.setdefault(func.group(1), set()).add(f"{target}.{name}")
    filters: dict[str, re.Pattern] = {}
    selects: re.Pattern | None = None
    longest: dict[tuple[str, str], float] = {}
    for line in log.splitlines():
        if m := STARTED_SHARD.match(line):
            filters[m.group(1)] = re.compile(m.group(2))
        elif m := SHARD_LOG.match(line):
            selects = filters.get(m.group(1))
        elif selects and (m := FINISHED.match(line)):
            suites = [s for s in declared.get(m.group(1), ()) if selects.search(f"{s}/")]
            for suite in suites:
                key = (suite, m.group(1))
                longest[key] = max(longest.get(key, 0.0), float(m.group(2)) / len(suites))
    total: dict[str, float] = {}
    for (suite, _), seconds in longest.items():
        total[suite] = total.get(suite, 0.0) + seconds
    return {suite: round(seconds) for suite, seconds in sorted(total.items()) if seconds >= 10}


def width(cores: int, memory_gb: float, override: str = "") -> int:
    """Test processes to run at once: a quarter of the cores and no more than memory holds at PROCESS_GB each.
    CMUX_NEXT_SWIFT_TEST_WIDTH overrides it.

    Half the cores (7 on a 14-core mini, each process running up to 6 tests at once) was too many for one window
    server: suites that pass alone at the base turned red only in the shards, on waits that ran out
    (WorkspaceGroupPinLiveTests, WorkspaceNothingToDoRefusalTests, ClickedLinkFocusTests), a focus intent another
    process moved (RapidWorkspaceCreateTests) and a scroll restore (BrowserEngineStateRestoreTests): #26809 run
    40874507839 against cmux-ci at the base, 62f2281957e0."""
    if override.strip():
        return max(1, int(override))
    return max(1, min(cores // 4, int(memory_gb // PROCESS_GB)))


def runner_width() -> int:
    cores = os.cpu_count() or 2
    try:
        memory_gb = int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True, check=True)
                        .stdout.strip()) / 2**30
    except (OSError, ValueError, subprocess.CalledProcessError):
        memory_gb = PROCESS_GB * 2
    return width(cores, memory_gb, os.environ.get("CMUX_NEXT_SWIFT_TEST_WIDTH", ""))


LOCKED = "database is locked"
# The test helper is running: Swift Testing or XCTest has printed its first line.
RAN = re.compile(r"^(?:[◇✔✘↪━] Test |Test Suite ')", re.M)
# A test actually ran: a swift-testing run or an XCTest pass that counted one. "◇ Test run started." and XCTest's
# "Executed 0 tests" match RAN even when the filter found no test, as a shard whose bundle is gone or misnamed does.
RAN_TESTS = re.compile(r"(?:Test run with [1-9][0-9]* tests?\b|Executed [1-9][0-9]* tests?\b)")
# A suite's own lines, by type name. A suite with a display name prints it quoted, which no filter matches.
SUITE_OPENED = re.compile(r"^◇ Suite ([A-Za-z_][A-Za-z0-9_]*) started\.$")
SUITE_ENDED = re.compile(r"^[✔✘] Suite ([A-Za-z_][A-Za-z0-9_]*) (?:passed|failed) after ")
TEST_OPENED = re.compile(r"^◇ Test (?!run |case )(.+) started\.$")
TEST_ENDED = re.compile(r"^\S+ Test (?!run |case )(.+?)(?: with \d+ test cases?)? (?:(?:passed|failed) after |skipped)")
# The wrapper's own line for a run that ended before its tests did, and what ended it. The whole-run limit is not
# here: such a shard ran out of time, no suite of it hung.
CUT_SHORT = re.compile(r"cut short by (the stall rule|the test process ending before its summary|a crash of the test helper)")
# The same line whatever ended the run, the whole-run limit too.
ENDED_EARLY = re.compile(r"^::error title=cmux-next swift test cut short::", re.M)
# Every suite and test the log shows started, ended or skipped, by the name it prints; and XCTest's classes.
SEEN = re.compile(r"""^\S+ (?:Suite|Test) (?!run |case )(?:"(.+)"|([A-Za-z_]\w*)(?:\(.*?\))?) (?:started\.|passed after |failed after |skipped)""", re.M)
SEEN_XCTEST = re.compile(r"^Test Suite '(?:\w+\.)?(\w+)' started", re.M)
# How many suites of a shard the annotation names; the log lists them all.
NAMED = 20
# Swift Testing's own switch: 1 runs one test at a time, which after_cut needs to tell a hung test's suite.
ONE_AT_A_TIME = "SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"
# How long a shard may take to get its helper running before the next one starts anyway.
START_SECONDS = 180
# The least time a shard starts with. Each shard's hang limit was the time left to the pass's deadline, so one slow
# shard left the next ones a 60 s limit and they were cut short, and a cut-short run is never a base red: in run
# 41665450504 (width 1) shard 13 took 867 s, and shards 14 and 15 were killed at 60 s with 0 of their 447 finished
# tests failed. 450 s is the p90 of the 28 shards that finished in that run and in tip run 41675021587 (32-867 s,
# median 108 s). A shard with less than this left is spilled to the next step instead of started.
SHARD_FLOOR_SECONDS = 450
# How long past the deadline a shard may still run before the pass ends it. Each shard's wrapper gets the time left
# as its own whole-run limit, but its sampling and report run after that, and a helper that ignores TERM never ends:
# the deadline was only read between shards, so in run 48967827800 (job 150616195132) one shard held the broad pass
# 40 m 32 s, into the step's 40-minute timeout, the step was killed before it wrote the spill file, and the spilled
# step reran nothing. The broad pass's 2,280 s deadline plus this stays inside its 2,400 s step timeout.
KILL_GRACE_SECONDS = 60
# After TERM, how long a shard's process group gets before KILL.
TERM_SECONDS = 5


def end_group(proc: subprocess.Popen) -> None:
    """Ends a shard's whole process group (its wrapper, `swift test` and the test helper): TERM, then KILL."""
    for sig, wait in ((signal.SIGTERM, TERM_SECONDS), (signal.SIGKILL, TERM_SECONDS)):
        try:
            os.killpg(proc.pid, sig)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            proc.wait(timeout=wait)
            # The group can outlive its leader (a `sleep` or helper the wrapper started): KILL it too.
            if sig == signal.SIGTERM:
                continue
            return
        except subprocess.TimeoutExpired:
            continue


def after_cut(shard: dict, text: str) -> tuple[dict, str, list[str]] | None:
    """What is left of a shard whose test process hung or crashed: the shard without the suites that ended and without
    the suite of each test that started and never ended, how it ended ("hung" or "crashed") and those suites. A shard
    runs one test at a time (the step sets a parallelization width of 1), so a test belongs to the suite opened last; a
    suite around it is open too, did not hang, and runs again. None when the log names no such suite, or one that was
    left out already: another run would only end the same way."""
    cut = CUT_SHORT.search(text)
    if not cut:
        return None
    ended: set[str] = set()
    opened: list[str] = []
    tests: list[tuple[str, str]] = []
    for line in text.splitlines():
        if m := SUITE_OPENED.match(line):
            opened.append(m.group(1))
        elif m := SUITE_ENDED.match(line):
            ended.add(m.group(1))
            opened = [name for name in opened if name != m.group(1)]
        elif m := TEST_OPENED.match(line):
            tests.append((m.group(1), opened[-1] if opened else ""))
        elif m := TEST_ENDED.match(line):
            if at := [i for i, (name, _) in enumerate(tests) if name == m.group(1)]:
                del tests[at[0]]
    lost = list(dict.fromkeys(suite for _, suite in tests if suite)) or opened[-1:]
    if not lost or set(lost) & set(shard.get("lost", [])):
        return None
    # A name two of the shard's targets use: one of the two may not have run, so it is not taken as done.
    done = ended - set(shard.get("twice", {}))
    lost_so_far = [*shard.get("lost", []), *lost]
    skip = r"[./](" + "|".join(sorted(done | set(lost))) + ")/"
    rest = dict(shard, name=f"{shard['name']} after {lost[-1]}", lost=lost_so_far, skip=[*shard.get("skip", []), skip])
    return rest, "hung" if cut.group(1) == "the stall rule" else "crashed", lost


def seen(text: str) -> set[str]:
    """The names of the suites and tests a shard's log shows it got to."""
    return {a or b for a, b in SEEN.findall(text)} | set(SEEN_XCTEST.findall(text))


def never_ran(shard: dict, extra: list[str]) -> list[str]:
    """The suites the shard's filter selects, that no --skip leaves to another step, and that no process of the shard
    (`ran`) got to. A name two targets share counts as run once either of them ran: the log does not name the target."""
    skips = [*shard.get("skip", []), *(b for a, b in zip(extra, extra[1:]) if a == "--skip")]
    ran = set(shard.get("ran", []))
    return [suite for suite, shown in sorted(shard.get("suites", {}).items())
            if shown not in ran and not any(re.search(skip, f"{suite}/") for skip in skips)]


def report_never_ran(never: dict[str, list[str]]) -> int:
    """One red for every suite the pass lost, so a process that died never reads as a pass with fewer reds."""
    never = {name: suites for name, suites in never.items() if suites}
    lost = sum(map(len, never.values()))
    if not lost:
        return 0
    print("::group::suites that never ran", flush=True)
    for name, suites in never.items():
        print("\n".join(f"never ran ({name}): {suite}" for suite in suites), flush=True)
    print("::endgroup::", flush=True)
    parts = [f"{name}: {len(suites)} ({', '.join(suites[:NAMED])}{', ...' if len(suites) > NAMED else ''})"
             for name, suites in never.items()]
    print(f"::error title=cmux-next swift test suites never ran::{lost} suites never ran, because the test process of "
          f"their shard ended before it got to them. The red tests of this run are not all there are. {'; '.join(parts)}",
          flush=True)
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a", encoding="utf-8") as out:
            out.write(f"### {lost} Swift suites never ran\n\n" + "".join(f"- {part}\n" for part in parts) + "\n")
    return lost


class Ended(Exception):
    """The step ended the pass (its timeout or a cancel signalled it)."""


def starting(item: tuple) -> bool:
    """Whether a just-started shard's `swift test` may still be reading the build database."""
    _, proc, log, began = item
    if proc.poll() is not None or time.time() - began > START_SECONDS:
        return False
    try:
        return not RAN.search(log.read_text(encoding="utf-8", errors="replace"))
    except OSError:
        return True


def run(shards: list[dict], at_once: int, wrapper: str, extra: list[str], deadline: float,
        spill: Path | None = None) -> int:
    """Runs every shard, at most `at_once` at a time, longest first. Each shard's hang limit is the time left to
    `deadline` when it starts. With SPILL, a shard with less than SHARD_FLOOR_SECONDS left is written there for the
    `spilled` step instead of started; without it (the spilled step itself) a shard with less than a minute left
    still starts, so its stacks are sampled.

    A shard still running KILL_GRACE_SECONDS past the deadline is ended (its process group) and, with SPILL, written
    there for the next step; without it, it fails. A TERM or INT to the pass ends every shard and writes the running
    and unstarted ones to SPILL, so the spill file exists however the step ends."""
    pending = list(shards)
    spilled: list[dict] = []
    running: list[tuple[dict, subprocess.Popen, Path, float]] = []
    failed: list[str] = []
    rows: list[str] = []
    retried: set[str] = set()
    never: dict[str, list[str]] = {}

    def ended(signum, _frame):
        raise Ended(signum)

    previous = {}
    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            previous[sig] = signal.signal(sig, ended)
        except ValueError:  # not the main thread: no handler, the step's signal ends the pass as before
            pass
    try:
        status = _run(pending, spilled, running, failed, rows, retried, never, at_once, wrapper, extra, deadline,
                      spill)
    except Ended as signum:
        print(f"the pass was signalled ({signum}): ending {len(running)} running shards; "
              f"{len(running) + len(pending)} go to the spill file", flush=True)
        for shard, proc, _, _ in running:
            end_group(proc)
            spilled.append(shard)
        spilled.extend(pending)
        if spill is None:  # no step after this one runs them
            never.update({shard["name"]: never_ran(shard, extra) for shard in spilled})
        status = 143
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
    if spill is not None:
        # Written even when empty, so the next step tells "nothing spilled" from "this step never got here".
        spill.write_text(json.dumps({"width": at_once, "extra": extra, "shards": spilled,
                                     "tree": os.environ.get("CMUX_NEXT_TUI_TREE_PATH", "")}, indent=2))
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a", encoding="utf-8") as out:
            out.write(f"### Swift test shards ({at_once} at once)\n\n| shard | tests | seconds | exit |\n| --- | --- | --- | --- |\n")
            out.write("\n".join(rows) + "\n")
            out.write("".join(f"| {shard['name']} | {shard['tests']} | spilled | |\n" for shard in spilled) + "\n")
    if report_never_ran(never):
        status = status or 1
    return status


def _run(pending: list[dict], spilled: list[dict], running: list, failed: list[str], rows: list[str],
         retried: set[str], never: dict[str, list[str]], at_once: int, wrapper: str, extra: list[str],
         deadline: float, spill: Path | None) -> int:
    with tempfile.TemporaryDirectory(prefix="swift-test-shards-", dir=os.environ.get("RUNNER_TEMP")) as tmp:
        while pending or running:
            # One SwiftPM start at a time: each `swift test` opens .build/build.db before it runs the test
            # helper, and two at once fail with "database is locked" and run no test (run 40734897241).
            # The next shard starts once the last one's helper is running (or the last one ended).
            while pending and len(running) < at_once and not (running and starting(running[-1])):
                shard = pending.pop(0)
                if spill is not None and deadline - time.time() < SHARD_FLOOR_SECONDS:
                    spilled.append(shard)
                    print(f"{shard['name']} (~{shard['tests']} tests) has {max(0, int(deadline - time.time()))} s left, "
                          f"under its {SHARD_FLOOR_SECONDS} s floor: it runs in the next step", flush=True)
                    continue
                log = Path(tmp) / f"{shard['name'].replace(' ', '-')}.log"
                env = dict(os.environ, CMUX_NEXT_TEST_HANG_SECONDS=str(max(60, int(deadline - time.time()))))
                skips = [arg for pattern in shard.get("skip", []) for arg in ("--skip", pattern)]
                args = [wrapper, "--skip-build", "--ignore-lock", "--filter", shard["filter"], *skips, *extra]
                with log.open("w") as out:
                    # Its own process group, so the deadline ends the wrapper and everything under it.
                    proc = subprocess.Popen(args, stdout=out, stderr=subprocess.STDOUT, env=env, start_new_session=True)
                running.append((shard, proc, log, time.time()))
                print(f"started {shard['name']} (~{shard['tests']} tests, ~{shard.get('seconds', 0)} s): "
                      f"{shard['filter']}", flush=True)
            time.sleep(1)
            if time.time() >= deadline + KILL_GRACE_SECONDS:
                for item in [r for r in running if r[1].poll() is None]:
                    shard, proc, log, began = item
                    end_group(proc)
                    running.remove(item)
                    seconds = time.time() - began
                    print(f"::group::{shard['name']}: still running {KILL_GRACE_SECONDS} s past the deadline after "
                          f"{seconds:.0f} s; ended", flush=True)
                    sys.stdout.write(log.read_text(encoding="utf-8", errors="replace"))
                    print("::endgroup::", flush=True)
                    rows.append(f"| {shard['name']} | {shard['tests']} | {seconds:.0f} | ended at the deadline |")
                    got_to = seen(log.read_text(encoding="utf-8", errors="replace"))
                    shard = dict(shard, ran=sorted(got_to | set(shard.get("ran", []))))
                    if spill is not None:
                        spilled.append(shard)
                        print(f"::warning title=cmux-next swift test shard past the deadline::{shard['name']} ran "
                              f"{seconds:.0f} s, past the pass deadline; it runs again in the next step", flush=True)
                    else:
                        failed.append(shard["name"])
                        never[shard["name"]] = never_ran(shard, extra)
                        print(f"::error title=cmux-next swift test shard past the deadline::{shard['name']} ran "
                              f"{seconds:.0f} s, past the step deadline: {shard['filter']}", flush=True)
            for item in [r for r in running if r[1].poll() is not None]:
                shard, proc, log, began = item
                running.remove(item)
                seconds = time.time() - began
                print(f"::group::{shard['name']}: exit {proc.returncode} after {seconds:.0f} s", flush=True)
                sys.stdout.write(log.read_text(encoding="utf-8", errors="replace"))
                print("::endgroup::", flush=True)
                text = log.read_text(encoding="utf-8", errors="replace")
                if proc.returncode != 0 and shard["name"] not in retried and LOCKED in text and not RAN.search(text):
                    # Lost the build database to another SwiftPM before any test ran: run it again, once.
                    retried.add(shard["name"])
                    pending.insert(0, shard)
                    print(f"{shard['name']}: the build database was locked before any test ran; starting it again",
                          flush=True)
                    continue
                rows.append(f"| {shard['name']} | {shard['tests']} | {seconds:.0f} | {proc.returncode} |")
                ended_early = ENDED_EARLY.search(text) or shard.get("lost")
                if ended_early:
                    shard = dict(shard, ran=sorted(seen(text) | set(shard.get("ran", []))))
                if proc.returncode != 0 and (cut := after_cut(shard, text)):
                    # One hung suite used to end every later suite of its shard: each whole run of 2026-12-24 lost
                    # suites in six shards that way. The shard goes on without the suite that ended it.
                    rest, how, suites = cut
                    failed.append(shard["name"])
                    for suite in suites:
                        both = shard.get("twice", {}).get(suite)
                        print(f"::error title=cmux-next swift test suite {how}::{suite} {how} in {shard['name']}; "
                              "the shard's other suites run on without it"
                              + (f" ({' and '.join(both)} each have a suite of that name, and both are left out)"
                                 if both else ""), flush=True)
                    pending.insert(0, rest)
                    continue
                if ended_early:
                    never[shard["name"]] = never_ran(shard, extra)
                if (proc.returncode == 0 and shard.get("tests", 0) > 0 and not shard.get("lost")
                        and not RAN_TESTS.search(text)):
                    # Exit 0 with no test run is no pass: the shard's filter matched nothing in the bundle it found.
                    failed.append(shard["name"])
                    print(f"::error title=cmux-next swift test shard ran no test::{shard['name']} exited 0 but ran none "
                          f"of its ~{shard['tests']} tests: {shard['filter']}", flush=True)
                    continue
                if proc.returncode != 0:
                    failed.append(shard["name"])
                    print(f"::error title=cmux-next swift test shard red::{shard['name']} exited {proc.returncode}: "
                          f"{shard['filter']}", flush=True)
    return 1 if failed else 0


def heavy_module():
    """main-thread-heavy-suites.py, which names the heavy suites, as a module."""
    path = Path(__file__).resolve().with_name("main-thread-heavy-suites.py")
    spec = importlib.util.spec_from_file_location("main_thread_heavy_suites", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def heavy_plan(tests_root: Path, targets: str) -> tuple[list[dict], list[dict]]:
    """The main-thread-heavy suites as (side by side, alone), longest measured first: each with its watchdog limits."""
    heavy = heavy_module()
    suites = heavy.heavy_suites(tests_root, targets)
    declared, timed = heavy.suite_time_limits(tests_root, suites), heavy.alone(tests_root, suites)
    measured = json.loads(SUITE_SECONDS.read_text(encoding="utf-8"))
    rows = []
    for target, name in suites:
        hang, stuck = heavy.watchdog_limits(declared.get((target, name), 0))
        rows.append({"suite": f"{target}.{name}", "hang": hang, "stuck": stuck, "alone": (target, name) in timed})
    rows.sort(key=lambda row: -measured.get(row["suite"], 0))
    return [row for row in rows if not row["alone"]], [row for row in rows if row["alone"]]


def product_args(tool: Path | None, suite: str) -> list[str]:
    """`--test-product` with the suite's own test bundle, so no other bundle of the package starts; [] when TOOL
    (scripts/ci/swift_test_product.py) is not there or names none."""
    if tool is None or not tool.is_file():
        return []
    found = subprocess.run([sys.executable, str(tool), ".", suite], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    product = found.stdout.strip() if found.returncode == 0 else ""
    return ["--test-product", product] if product else []


def run_heavy(groups: list[tuple[list[dict], int]], wrapper: str, end: float | None, leave: float,
              extra: tuple[str, ...] | list[str] = (), tool: Path | None = None) -> int:
    """Runs every heavy suite in a process of its own: each group's suites at most its width at a time, the groups one
    after the other. A suite starts only while its run limit still fits before END (epoch seconds) less LEAVE; the ones
    that do not are named in one red, and the step ends with its results. One `swift test` starts at a time, as in _run.
    A suite whose filter found no test is red: `swift test` ends with 0 then. A TERM or INT ends every running suite."""
    red: list[str] = []
    skipped: list[str] = []
    running: list[tuple[dict, subprocess.Popen, Path, float]] = []

    def ended(signum, _frame):
        raise Ended(signum)

    previous = {sig: signal.signal(sig, ended) for sig in (signal.SIGTERM, signal.SIGINT)}
    try:
        with tempfile.TemporaryDirectory(prefix="swift-test-heavy-", dir=os.environ.get("RUNNER_TEMP")) as tmp:
            for rows, at_once in groups:
                pending, retried = list(rows), set()
                print(f"{len(pending)} main-thread-heavy suites, {at_once} at once", flush=True)
                while pending or running:
                    while pending and len(running) < at_once and not (running and starting(running[-1])):
                        row = pending.pop(0)
                        if end is not None and time.time() + row["hang"] + leave > end:
                            skipped.append(row["suite"])
                            continue
                        log = Path(tmp) / f"{row['suite']}.log"
                        env = dict(os.environ, CMUX_NEXT_TEST_HANG_SECONDS=str(row["hang"]),
                                   CMUX_NEXT_TEST_STUCK_SECONDS=str(row["stuck"]))
                        args = [wrapper, *extra, "--skip-build", "--ignore-lock", "--no-parallel",
                                *product_args(tool, row["suite"]), "--filter", re.escape(row["suite"]) + r"\b"]
                        with log.open("w") as out:
                            proc = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT,
                                                    env=env, start_new_session=True)
                        running.append((row, proc, log, time.time()))
                    for item in [r for r in running if r[1].poll() is not None]:
                        row, proc, log, began = item
                        running.remove(item)
                        text = log.read_text(encoding="utf-8", errors="replace")
                        if proc.returncode != 0 and row["suite"] not in retried and LOCKED in text and not RAN.search(text):
                            retried.add(row["suite"])
                            pending.insert(0, row)
                            continue
                        print(f"::group::{row['suite']} (run limit {row['hang']} s, stuck limit {row['stuck']} s, "
                              f"took {time.time() - began:.0f} s)", flush=True)
                        sys.stdout.write(text)
                        if proc.returncode != 0:
                            red.append(row["suite"])
                            print(f"::error title=main-thread-heavy suite red::{row['suite']}", flush=True)
                        elif not RAN_TESTS.search(text):
                            red.append(row["suite"])
                            print(f"::error title=main-thread-heavy suite ran no test::{row['suite']}", flush=True)
                        print("::endgroup::", flush=True)
                    time.sleep(0.2)
    except Ended as signum:
        print(f"the step was signalled ({signum}): ending {len(running)} running suites", flush=True)
        for _, proc, _, _ in running:
            end_group(proc)
        return 143
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
    if skipped:
        print(f"::error title=main-thread-heavy suites not run::{len(skipped)} suites did not fit before the job's deadline "
              f"at {time.strftime('%H:%M', time.gmtime(end))}Z (JOB_END_EPOCH): {' '.join(skipped)}", flush=True)
    return 1 if red or skipped else 0


def one_process(name: str, extra: list[str], tests_root: Path) -> dict:
    """What a step runs in one process, as a shard: EXTRA is its `--filter`, `--skip`s and other `swift test` arguments."""
    chosen = "|".join(f"(?:{b})" for a, b in zip(extra, extra[1:]) if a == "--filter")
    names = {f"{target.name}.{suite}": shown for target in sorted(tests_root.iterdir()) if target.is_dir()
             for suite, shown in suites_to_run(target).items() if re.search(chosen, f"{target.name}.{suite}/")}
    where: dict[str, list[str]] = {}
    for suite in names:
        target, _, short = suite.rpartition(".")
        where.setdefault(short, []).append(target)
    return {"name": name, "filter": chosen, "tests": 0, "suites": names,
            "twice": {short: targets for short, targets in where.items() if len(targets) > 1}}


def run_one(name: str, wrapper: str, extra: list[str], tests_root: Path, deadline: float) -> int:
    """Runs a step's one process with the shards' rule for a hang or a crash: the suite that ended it is red by name and
    the others run on in a fresh process.

    A pass that runs tests side by side has several suites open when it is cut short, and its log does not say which of
    them hung. Its unfinished suites then run again one at a time, where the log does say it."""
    shard = one_process(name, extra, tests_root)
    rest = [arg for i, arg in enumerate(extra) if arg != "--filter" and extra[i - 1:i] != ["--filter"]]
    if "--no-parallel" in rest or os.environ.get(ONE_AT_A_TIME) == "1":
        return run([shard], 1, wrapper, rest, deadline)

    def ended_by(signum, _frame):
        raise Ended(signum)

    with tempfile.TemporaryDirectory(prefix="swift-test-one-", dir=os.environ.get("RUNNER_TEMP")) as tmp:
        log = Path(tmp) / "log"
        previous = {sig: signal.signal(sig, ended_by) for sig in (signal.SIGTERM, signal.SIGINT)}
        with log.open("w") as out:
            proc = subprocess.Popen([wrapper, "--skip-build", "--filter", shard["filter"], *rest], stdout=out,
                                    stderr=subprocess.STDOUT, start_new_session=True)
            try:
                code = proc.wait()
            except Ended as signum:
                print(f"the step was signalled ({signum}): ending {name}", flush=True)
                return 143
            finally:
                for sig, handler in previous.items():
                    signal.signal(sig, handler)
                end_group(proc)
                sys.stdout.write(log.read_text(encoding="utf-8", errors="replace"))
                sys.stdout.flush()
        text = log.read_text(encoding="utf-8", errors="replace")
    if code == 0 or not CUT_SHORT.search(text):
        return code
    ended = {m.group(1) for m in map(SUITE_ENDED.match, text.splitlines()) if m} - set(shard["twice"])
    print(f"::error title=cmux-next swift test pass cut short::{name} was cut short with {len(ended)} of "
          f"{len(shard['suites'])} suites done; the others run again one at a time", flush=True)
    shard["ran"] = sorted(seen(text))
    if ended:
        shard["skip"] = [r"[./](" + "|".join(sorted(ended)) + ")/"]
    os.environ[ONE_AT_A_TIME] = "1"
    run([shard], 1, wrapper, ["--no-parallel", *rest], deadline)
    return code


def run_spilled(spill: Path, wrapper: str, deadline: float) -> int:
    """Runs the shards SPILL lists with the broad pass's skips and same-tree path, no floor and no further spill. A
    missing or unreadable file fails: the broad pass writes one whenever it ends, so its shards' verdicts are lost."""
    try:
        data = json.loads(spill.read_text())
        shards, extra, at_once = data["shards"], data["extra"], int(data["width"])
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"::error title=cmux-next swift test spilled shards::cannot read {spill}: {error}", flush=True)
        return 1
    if not shards:
        print("no shard was spilled: the broad pass ran every shard", flush=True)
        return 0
    if data.get("tree"):
        os.environ["CMUX_NEXT_TUI_TREE_PATH"] = data["tree"]
    print(f"{len(shards)} spilled shards, {at_once} at once", flush=True)
    return run(shards, at_once, wrapper, extra, deadline)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    spilled = sub.add_parser("spilled", help="run the shards a run --spill pass had no time for")
    spilled.add_argument("--from", dest="spill", type=Path, required=True)
    spilled.add_argument("--wrapper", required=True)
    spilled.add_argument("--deadline", type=float, required=True)
    one = sub.add_parser("one", help="run a step's one process: after a hang or a crash its other suites run on")
    one.add_argument("--name", required=True, help="what the log calls it")
    one.add_argument("--tests-root", type=Path, default=Path("Tests"))
    one.add_argument("--wrapper", required=True)
    one.add_argument("--deadline", type=float, required=True, help="epoch seconds it must end by")
    one.add_argument("extra", nargs=argparse.REMAINDER, help="-- then --filter and the other `swift test` arguments")
    for name in ("plan", "run"):
        p = sub.add_parser(name)
        p.add_argument("--package", type=Path, default=Path("Package.swift"))
        p.add_argument("--tests-root", type=Path, default=Path("Tests"))
        p.add_argument("--targets", default="all", help="'all' or the selected test targets, space-separated")
        p.add_argument("--exclude", action="append", default=[], help="a test target a step of its own runs")
    sub.choices["run"].add_argument("--wrapper", required=True)
    sub.choices["run"].add_argument("--deadline", type=float, required=True, help="epoch seconds the pass must end by")
    sub.choices["run"].add_argument("--spill", type=Path, help="write shards with under SHARD_FLOOR_SECONDS left here")
    sub.choices["run"].add_argument("extra", nargs=argparse.REMAINDER, help="-- then arguments every shard gets")
    sub.add_parser("width")
    heavy = sub.add_parser("heavy", help="run the main-thread-heavy suites, each in a process of its own")
    heavy.add_argument("--tests-root", type=Path, default=Path("Tests"))
    heavy.add_argument("--targets", default="all")
    heavy.add_argument("--wrapper", required=True)
    heavy.add_argument("--end", default="", help="epoch seconds the job ends at; empty: no limit")
    heavy.add_argument("--leave", type=float, default=90, help="seconds kept free before --end")
    heavy.add_argument("--product-tool", type=Path, help="scripts/ci/swift_test_product.py: names a suite's test bundle")
    heavy.add_argument("extra", nargs=argparse.REMAINDER, help="-- then arguments every suite's `swift test` gets")
    seconds = sub.add_parser("seconds", help="write swift-test-suite-seconds.json from a full pass's log")
    seconds.add_argument("log", type=Path)
    seconds.add_argument("--package", type=Path, default=Path("Package.swift"))
    seconds.add_argument("--tests-root", type=Path, default=Path("Tests"))
    args = parser.parse_args(argv)
    if args.command == "width":
        print(runner_width())
        return 0
    if args.command == "seconds":
        found = seconds_from_log(args.tests_root, args.package, args.log.read_text(encoding="utf-8", errors="replace"))
        SUITE_SECONDS.write_text(json.dumps(found, indent=1, sort_keys=True) + "\n", encoding="utf-8")
        print(f"{len(found)} suites of 10 s or more, {sum(found.values())} s: {SUITE_SECONDS}")
        return 0
    if args.command == "spilled":
        return run_spilled(args.spill, args.wrapper, args.deadline)
    if args.command == "heavy":
        beside, by_themselves = heavy_plan(args.tests_root, args.targets)
        return run_heavy([(beside, runner_width()), (by_themselves, 1)], args.wrapper,
                         float(args.end) if args.end.strip() else None, args.leave,
                         args.extra[1:] if args.extra[:1] == ["--"] else args.extra, args.product_tool)
    if args.command == "one":
        given = args.extra[1:] if args.extra[:1] == ["--"] else args.extra
        return run_one(args.name, args.wrapper, given, args.tests_root, args.deadline)
    at_once = runner_width()
    # The shard count stays at least SHARDS whatever the width: a process's windows pile up over its run, so a
    # bigger shard slows down (one process of ~6,300 tests fell from ~2,000 to ~100 tests a minute).
    shards = plan(args.tests_root, args.package, args.targets, max(at_once * 2, SHARDS), set(args.exclude))
    if args.command == "plan":
        print(json.dumps({"width": at_once, "shards": shards}, indent=2))
        return 0
    extra = args.extra[1:] if args.extra[:1] == ["--"] else args.extra
    print(f"{len(shards)} shards, {at_once} at once", flush=True)
    return run(shards, at_once, args.wrapper, extra, args.deadline, args.spill)


if __name__ == "__main__":
    sys.exit(main())
