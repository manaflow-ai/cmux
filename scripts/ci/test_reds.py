#!/usr/bin/env python3
"""Whether a red test job is the base's or the pull request's own, judged per test.

The one classifier every "red on the base, so not ours" decision uses for a job that runs tests: cmux's
gh-merge-green excuse (scripts/ci/base_red_excuse.py), HQ's next-autoland and
leo-workspace's lane tools load this file from feat-cmux-next rather than keep a copy.

Why per test (2026-10-28): cmux#26346 landed while its own `cmux-next swift test` job was red. The job was red
on the base too, so the red read as a base red, but on the pull request the test helper had died on signal 6
in the Chief's first-open intro (an NSStackView exception, the crash users then hit at launch), and the base's
red was other tests. A job-level comparison hid a real crash. So:

1. Each failing test is compared, not the job. A test that fails on the head and passes or does not run on the
   base is the head's own red.
2. A test that crashed (a signal, an abort, an EXC_* exception, a Swift `Fatal error`, an uncaught exception,
   XCTest's "crashed" and restart lines) is the head's own red whatever the base shows: a crash on both sides
   is still a crash this head ships with.
3. A head whose per-test results cannot be read (the log is cut, the run ended early, the watchdog stopped it,
   or a summary counts fewer tests than ran) is the head's own red: an unreadable red fails closed.
4. No base log, or one that names no failing test while the head's does, excuses nothing.

It reads Swift Testing, XCTest, xcodebuild and xcresult, cargo test, unittest, pytest, `go test` and `bun test` output (a bun
failure is `FILE > TEST`; a bun run that printed no closing ` N pass` / ` N fail` counts after its last result was cut
short). It reads only what the steps printed, never the runner's echo of a step's script (echoed).

    test_reds.py classify --head HEAD.log [--base BASE.log] [--job NAME] [--base-name feat-cmux-next] [--json]

    test_reds.py runner --job JOB.json [--annotations ANNOTATIONS.json] [--log LOG]

says whether a failed job lost its runner or was shut down under (lost_runner: infra, no verdict, re-run it;
exit 0) or has a verdict (exit 1).
`classify` prints one line per reason and exits 0 when the job's red is the base's, 1 when it is the head's own and 2
when the log names no failing test, crash or cut-short run (not a test red: the caller judges it as before).

Gallery health (scripts/gallery-matrix/health.ts) is judged the same way, per state, from the health.json a shard
writes: a broken state (it errors, never readies, or its play cannot reach it) or one over its ready-time budget
is the base's only when the same state is red the same way on the base (any budget miss is one kind; a broken
state's reason is its kind, numbers aside). A render that crashed, or a shard with no whole health.json, is the
head's own. gallery-health.yml replays a pull request's red states on the base it merged with and asks:

    test_reds.py gallery --head HEAD/health.json --entries               the entries of those states
    test_reds.py gallery --head HEAD/health.json --states                the red states (entry#variant) it replays
    test_reds.py gallery --head HEAD/health.json --base BASE/health.json [--base ...] [--annotate] [--json]

with the same exit codes (`--entries` and `--states` exit 1 when the head's red is its own whatever the base shows).
"""
from __future__ import annotations

import argparse
import copy
import importlib.util
import json
import os
import re
import sys
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.error import URLError
import urllib.request

_STDLIB_URLOPEN = urllib.request.urlopen
urlopen = _STDLIB_URLOPEN
_HTTP_POOL = None


def _http_pool():
    global _HTTP_POOL
    if _HTTP_POOL is None:
        here = str(Path(__file__).resolve().parent)
        if here not in sys.path:
            sys.path.insert(0, here)
        import deadline_http  # noqa: PLC0415
        _HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
    return _HTTP_POOL

# Each line of `gh run view --log` or of the job-logs endpoint starts with its time.
STAMP = re.compile(r"^(?:[^\t]*\t[^\t]*\t)?﻿?\d{4}-\d\d-\d\dT[\d:.]+Z ?")
# Every line boundary of a log: exactly what str.splitlines() splits on (\r\n is \r then \n), the split every reader
# of lines uses (test_reds.py's log_lines, lines_of and unjudged; failed_steps_log.py's lines_of and step_owners). No
# escape spans one. test_reds.py and failed_steps_log.py each hold this block, byte for byte: readers elsewhere load
# test_reds.py alone, and failed_steps_log.py is vendored whole. tests/test_base_red_excuse.py's SingleSourceLogReader
# fails when the two differ.
LINE_BOUNDARIES = "\n\r\v\f\x1c\x1d\x1e\x85\u2028\u2029"
# A terminal escape: a CSI sequence (colour, cursor) or an OSC one (a hyperlink, a title), as base_red_excuse reads them.
# An OSC ends at its FIRST terminator (BEL or ST, `ESC \\`), another escape or a line boundary, whichever comes first:
# a body that ran to the log's last ST deleted every line between two titles, a new failure with them, and the judge
# excused it (cmux#41382's review F1); one that ran across a bare CR deleted the failure line splitlines() puts after
# it (#41390's review F1). One opened on a line and closed on a later one is cut at each line's end, its stray BEL or
# ST removed on its own, so no escape spans a line: its title text stays, never a failure line goes. A CSI's bytes
# (0x20-0x7E) hold no boundary.
ANSI = re.compile(r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b" + LINE_BOUNDARIES + r"]*(?:\x07|\x1b\\)?|\\)|\x07")

FAILED = (
    # Swift Testing: `name()`, or a display name (`@Test("A capped plan …")` prints `✘ Test "A capped plan …"`).
    re.compile(r"✘ Test (\"[^\"\n]*\"|[^✘\n]+?\)) (?:recorded an issue|(?:with \d+ test cases? )?failed)"),
    re.compile(r"Test Case '-\[(\S+ \S+)\]' failed"),  # XCTest
    re.compile(r"^test (\S+) \.\.\. FAILED$"),  # cargo test
    # unittest, with a subTest's message and parameters kept (`FAIL: test_x (mod.C.test_x) [msg] (path='a.py')`):
    # a lint that reports each offender as its own subTest is one red per offender, so a new offender inside a test
    # the base already fails is a new failing item, never "the same red" (hq excuse-key-drops-identity, 2026-11-22).
    re.compile(r"^(?:FAIL|ERROR): (\S+ \([^)]+\)(?: .*\S)?)\s*$"),
    re.compile(r"^FAILED (\S+::\S+)"),  # pytest
    re.compile(r"^not ok \d+ - (.+)$"),  # TAP
    # vitest's failure heading: ` FAIL  test/x.test.ts > <describe> > <test>` (backend/apps/api, workerd pool).
    re.compile(r"^\s*FAIL\s+(?:(?:\|[^|]*\||[\w-]+)\s+)?(\S+\.(?:test|spec)\.[cm]?[jt]sx?(?: > .+))$"),
    # go test: `--- FAIL: TestName (0.00s)`, a subtest indented under its parent (`    --- FAIL: TestName/case`).
    # Unread, a Go job named no test and the excuse compared its last words (`FAIL`), the same on every red Go run, so
    # a head that failed a test the base passed was excused as the base's red (cmuxterm-hq#45339 at e85830ae: 'go vet
    # + go test' failed TestAnAskPRsLookLeadsTheUnmergedLooksWithABoundedHeadStart, main failed five others).
    re.compile(r"^\s*--- FAIL: (\S+) \("),
)
GO_FAILED = FAILED[-1]
# go test's per-package verdict, `FAIL\tPKG\tN.NNNs` or `FAIL\tPKG [build failed]` (or `[setup failed]`): a package
# that failed with no `--- FAIL:` line since the previous one (a compile error, a panic outside a test, a timeout's
# panic) names no test, so it is unnamed (runner_unnamed) and never excused.
GO_PACKAGE_FAILED = re.compile(r"^FAIL\t\S+(?:\t[\d.]+s| \[(?:build|setup) failed\])\s*$")
# go test's own deadline (`-timeout`, 10m by default): the test binary panics `panic: test timed out after 12m0s`,
# lists the tests running then, dumps its goroutines and the package line ends it, `FAIL\tPKG\t720.288s`. That panic
# names the package and its bound, never which test is slow (whichever happened to run last), so its failure is
# `PKG: test timed out after BOUND` (go_timeouts): a head and a base whose same package ran past the same bound fail
# the same way, whichever test each was running. cmuxterm-hq#52075 at 7dc1612c (2026-12-09, run 48260370131) and main
# (run 48262042137) both timed out build-fleet/cmd/controller after 12m0s, running different tests; the package line
# named no test, so the head's red was refused as "its log reports more failing tests than it names".
GO_TIMEOUT = re.compile(r"^panic: test timed out after (\S+)$")
GO_PACKAGE = re.compile(r"^FAIL\t(\S+)\t[\d.]+s\s*$")


def go_timeouts(lines) -> list[str]:
    """`PKG: test timed out after BOUND`, once per package line a go test deadline panic (GO_TIMEOUT) ended."""
    found: list[str] = []
    bound = None
    for text in lines:
        if text.startswith("panic: ") and (match := GO_TIMEOUT.match(text)):
            bound = match.group(1)
        elif text.startswith("FAIL\t") and GO_PACKAGE_FAILED.match(text):
            if bound is not None and (match := GO_PACKAGE.match(text)):
                found.append(f"{match.group(1)}: test timed out after {bound}")
            bound = None
        elif text.startswith("ok  \t"):
            bound = None
    return found


# go test's compile failure: `# PKG [PKG.test]` (or `# PKG`), the compiler's `FILE.go:L:C: MESSAGE` lines (a CI gate
# may re-print each as `##[error]FILE.go:...`), and, anywhere in the log (go test prints the package verdicts in
# order and the build output after them), `FAIL\tPKG [build failed]`. The package line names no test, so it read as
# unnamed and was never excused, even when base failed to compile the same way: cmuxterm-hq#52519 at 78cc5e14
# (2026-12-09, run 48314665884) and main both failed cmd/controller with `undefined: clientbundle.AgentHosts` at the
# same two lines. Its failure is `PKG: build failed: ERRORS`, the compiler's lines sorted and joined whole (file, line,
# column and message), so it is excused only when base printed exactly those lines for that package; a package line
# with no compiler line under its header stays unnamed.
GO_BUILD_HEADER = re.compile(r"^# (\S+)(?: \[\S+\])?\s*$")
GO_COMPILE_ERROR = re.compile(r"^(?:##\[error\])?(\S+\.go:\d+(?::\d+)?: \S.*?)\s*$")
GO_BUILD_FAILED = re.compile(r"^FAIL\t(\S+) \[build failed\]\s*$")


def go_compile_errors(lines) -> dict[str, list[str]]:
    """{PKG: the compiler's error lines under its `# PKG` header (GO_COMPILE_ERROR), sorted}, for each header."""
    found: dict[str, set[str]] = {}
    pkg = None
    for text in lines:
        if text.startswith("# ") and (match := GO_BUILD_HEADER.match(text)):
            pkg = match.group(1)
            continue
        if pkg is not None and ".go:" in text and (match := GO_COMPILE_ERROR.match(text)):
            found.setdefault(pkg, set()).add(match.group(1))
            continue
        pkg = None
    return {name: sorted(errors) for name, errors in found.items()}


def go_build_failures(lines) -> list[str]:
    """`PKG: build failed: ERRORS`, once per `FAIL\tPKG [build failed]` line whose package printed compiler lines."""
    lines = list(lines)
    if not any(text.startswith("FAIL\t") and "[build failed]" in text for text in lines):
        return []
    errors = go_compile_errors(lines)
    return [f"{match.group(1)}: build failed: {'; '.join(errors[match.group(1)])}" for text in lines
            if text.startswith("FAIL\t") and (match := GO_BUILD_FAILED.match(text)) and errors.get(match.group(1))]
# Where a display-named Swift Testing failure recorded its issue: `✘ Test "name" recorded an issue [with N
# arguments ...] at <File>.swift:<line>:<col>: <expectation text>`. A `@Test("...")` name prints with no suite,
# and suites run interleaved (three were open at once in
# tests/fixtures/test_reds/26346-head-run-40620080851.log), so the enclosing suite cannot be read from the line;
# the issue's file can, and two suites with the same display name are in different files. The source location is
# the FIRST ` at <file>.swift:<line>:<col>` after the optional `with N arguments ...` clause, which is where
# Swift Testing prints it: the expectation text follows on the same line and can quote another location
# ("raised at Other.swift:14:2"), so scanning greedily to the last one records the wrong file and a shared base
# red then reads as the head's own. The arguments clause is skipped non-greedily, since an argument value may
# hold a `.swift:` of its own (cmux#35902). The filename class takes `/` so a module-relative location
# (`Package/CloudPlanTests.swift`) records its file instead of nothing (cmux#35961).
# A function name (`offByDefault()`) prints with no suite either, and 107 of CmuxNext's 27,533 are in more than one suite
# (2026-12-25), so its files are read too. The name stops at the next ✘, so a long line is read once.
ISSUE_SITE = re.compile(r'✘ Test ("[^"\n]*"|[^"\s✘][^✘\n]*?\)) recorded an issue(?: with \d+ argument.*?)? at '
                        r'([\w/+.-]+\.swift):\d+:\d+')
# Swift Testing emits type suites without quotes and custom suite names in quotes.
SUITE_FAILED = re.compile(r'✘ Suite ("[^"]+"|\S+) (?:recorded an issue|failed)\b')
# A failed test case read from an xcresult bundle (`xcresulttool get test-results tests`, as the iOS kit job prints
# it): `FAILED: <scheme> / <target> / <suite> / <test>()`, named `<suite>.<test>()` like xcodebuild's own
# `Failing tests:` list (`\t<suite>.<test>()` lines under it, up to a blank line).
XCRESULT_FAILED = re.compile(r"^FAILED: (?:.+ / )?([^/]+?) / ([^/]+?\(.*\))$")
XCODEBUILD_FAILING = "Failing tests:"
XCODEBUILD_FAILED = re.compile(r"^\s+(\S+\.\S+\(.*\))$")
# The runner echoes each step before running it: `##[group]Run <first line>`, the step's script (or nothing for an
# action), then its `shell:` line and its `with:` / `env:` blocks, then `##[endgroup]`. That is the step's source,
# not its output: a script that prints, greps or filters test names, or has an `echo "::error::..."` branch, puts
# them in every run's log, green or red (2026-10-30: cmux#28145 excused because base run 41138142557 echoed the
# kit step's script). A group is an echo only when it closes before any other group opens and ends in the runner's
# settings block: from its first `shell:`, `with:` or `env:` line to its `##[endgroup]`, every line is one of those or
# an indented value under them. A step's own `::group::Run ...` output does not end that way, so it is read.
ECHO_START = re.compile(r"^(?:﻿)?##\[group\]Run ")
ECHO_SETTINGS = re.compile(r"^(?:shell: \S.*|with:|env:)$")
ECHO_VALUE = re.compile(r"^  \S")
GROUP_EDGE = re.compile(r"^##\[(?:group|endgroup)\]")
# A line that says the job ran tests at all.
RAN = re.compile(r"[◇✔✘] (?:Test|Suite) |Test Case '-\[|Test Suite '|^test \S+ \.\.\. |^running \d+ tests?$|"
                 r"^Ran \d+ tests? in |^=+ (?:test session starts|FAILURES)|Executed \d+ tests?|^not ok \d+ - ")

SIGNAL = re.compile(r"(?i:exited with unexpected signal code (\d+)|died on signal (\d+)|exited with signal (?:code )?(\d+)|"
                    r"\(signal: (\d+)|terminated by signal (\d+)|signal (\d+) \(SIG[A-Z]+\))")
SIGNAL_NAMES = {"SIGABRT": "6", "SIGSEGV": "11", "SIGBUS": "10", "SIGILL": "4", "SIGTRAP": "5", "SIGKILL": "9",
                "SIGFPE": "8"}
# What a tool or the runtime prints when a test process dies: matched anywhere in a line.
CRASH = re.compile(r"exited with unexpected signal code|died on signal \d|Terminating app due to uncaught exception|"
                   r"terminating due to uncaught exception|Restarting after unexpected exit, crash, or test timeout|"
                   r"Test Case '[^']*' crashed|Fatal Python error|process didn't exit successfully: .*\(signal: \d+",
                   re.I)
# Crash words a test's own assertion text may quote: a crash only at the start of a line (after an optional
# `file:line: `, `##[error]` or a shell's `script: line N: PID `), never in a test's result line.
CRASH_AT_START = re.compile(r"^(?:##\[error\]|::error[^:]*::)?(?:error: )?(?:\S+:\d+: )?(?:\S+: line \d+: +)?(?:\d+ +)?"
                            r"(?:Fatal error: |Thread \d+ Crashed|Exception Type: +EXC_|Abort(?:ed|\s+trap)\b|"
                            r"Segmentation fault|Illegal instruction|Bus error|Trace/breakpoint trap|"
                            r"(?:the )?(?:swift test run|test process|test helper) (?:exited|terminated) (?:with|by) signal)")
# A shell's report of a child it lost to a signal: `script: line N: PID Killed  cmd` (bash), or the same
# without the line (`PID Terminated`).
SHELL_SIGNAL = re.compile(r"^(?:\S+: line \d+: +)?\d+ +(Killed|Terminated|Hangup|Interrupt|Quit|User defined signal \d)"
                          r"(?::? \d+)? +\S")
SHELL_SIGNAL_NUMBERS = {"Killed": "9", "Terminated": "15", "Hangup": "1", "Interrupt": "2", "Quit": "3"}
# Such a report is a signal someone sent (a test that kills its own children, `timeout`), not a fault. It is a crash
# only in a step that failed or never finished: a step that printed no error and was followed by the next step passed,
# so a kill inside it is that test's own doing, not the job's red (2026-10-31: cmuxterm-hq's
# scripts/test-reload-cloud-terminate-app.sh kills the children it starts and passes, and every red in its Fleet
# tests job read as "the test process crashed (signal 9)"). A fault (`Segmentation fault`, a signal code from SwiftPM,
# an exit status of 128 + N) is a crash wherever it is.
STEP_ERROR = re.compile(r"^(?:##\[error\]|::error)")
# The same holds for a unit inside one step: a runner of many units in one step (cmuxterm-hq's
# scripts/ci/run_parallel.py: `::group::ok   NAME (exit 0, 8 s)`, the unit's log, `::endgroup::`) prints each unit's
# log under a header naming how the unit ended. A kill inside a unit whose header says exit 0 is that unit's own doing,
# even when another unit failed the step (2026-11-26: cmuxterm-hq#28312's Fleet tests, run 45790420707, read as "the
# test process crashed (signal 9)" from the terminate-app unit's cleanup while the step's one red was another unit).
# A crash needs the unit itself to end on the signal: its header then says a non-zero exit.
# A unit that failed on an ordinary exit status (1 to 127: its own assertion, as run_parallel prints it: `FAIL NAME (exit
# 1, 40 s)`) did not die on a signal either; a `Killed` line in its log is a passing test's output inside it
# (2026-12-09, hq#52466 and hq#52364, Skills tests / Tooling tests: the runner-guest test prints `Killed` for the
# runuser it stops, in a unit that exited 1 beside the same three exit-1 units red on main, and every PR read as "the
# test process crashed (signal 9)", never excused). A unit killed by a signal shows a negative status (-9, from
# os.waitstatus_to_exitcode) or 128 + N.
UNIT_PASSED = re.compile(r"^(?:##\[group\]|::group::)(?:ok|FAIL) +\S.* \(exit (?:[0-9]|[1-9][0-9]|1[01][0-9]|12[0-7]), \d+ s\)$")
UNIT_EDGE = re.compile(r"^(?:##\[(?:group|endgroup)\]|::(?:group|endgroup)::)")
# Actions may preserve only the shell status when a process dies after printing its test summary.
# A 128 + signal status is still an abnormal end; a complete summary cannot excuse it as a base red.
# Match the runner annotation, never a test name or an assertion quoting the diagnostic.
PROCESS_EXIT = re.compile(r"^(?:##\[error\]|::error[^:]*::)\s*Process completed with exit code (\d{1,3})\.?$")
# A signal or Mach exception named by a tool, the runtime or a crash report: a crash unless a test's own line
# quotes it.
SIGNALED = re.compile(r"(?:exited|terminated|killed|died) (?:with|by|on) (?:unexpected )?signal\b|\(signal: \d+|"
                      r"\bEXC_[A-Z][A-Z_]+\b|\b[Uu]ncaught (?:exception|signal)\b")
# SwiftPM's line for a killed test helper: it can land in the middle of a test's result line when output interleaves.
HELPER_KILLED = re.compile(r"Process '[^']+' exited with unexpected signal code \d+|"
                           r"^(?:##\[error\])?error: exited with unexpected signal code \d+", re.I)
# A test's own result and progress lines carry assertion text and arguments, never a runtime diagnostic.
TEST_LINE = re.compile(r"^[◇✔✘↪] (?:Test|Suite) |^Test Case '-\[")
# vitest's header above a test's own console output (`stderr | test/x.test.ts > <describe> > <test>`), up to the blank
# line that closes it: what the code under test logged, never a runtime diagnostic. cmux backend run 43060098319
# (2026-11-11): a test's JSON log line `"error":"claude exited on signal 9: "` (a fake runner it stops on purpose) read
# as "the test process crashed", though vitest failed cleanly on one assertion.
VITEST_CONSOLE = re.compile(r"^(?:stdout|stderr) \| (?:(?:\|[^|]*\||[\w-]+)\s+)?\S+\.(?:test|spec)\.[cm]?[jt]sx?(?: > .*)?$")
# workerd's log of an exception one request or promise of a Worker left uncaught (`uncaught exception; source =
# Uncaught (in promise); stack = ...`, `uncaught exception; exception = workerd/io/...`): workerd reports it and keeps
# serving, so it is that test's output, never the process ending. The same run printed 2447 of them (tests that drive
# a Durable Object's failing provisioning on purpose) and passed 1389 tests in that process.
WORKERD_UNCAUGHT = re.compile(r"^uncaught exception; (?:source|exception) = ")
# A harness's `--- ` section heading names what follows, never a crash itself: fresh_home_launch_smoke.py prints
# "--- the app's errors in the system log (an uncaught exception or assertion names itself here)" above every failed
# launch's log, and a relaunch over its time budget read as "the test process crashed" (cmuxterm-hq#7285, run
# 42053582212). Only that harness's known headings are exempt; any other line, `--- ` or not, still counts.
HEADING = re.compile(r"^--- (?:the app's errors in the system log \(an uncaught exception or assertion names itself "
                     r"here\)|app output \(last \d+ lines\))$")
XCTEST_RESTART = re.compile(r"(?:Restarting after unexpected exit, crash, or test timeout in|"
                            r"Test Case '-\[)(\S+)[ .](\w+)\]?'? crashed|"
                            r"Restarting after unexpected exit, crash, or test timeout in (\S+?)\.(\w+)\(\)")
# What the CI wrapper or GitHub prints when a run's results are cut short: an error line, never test output.
# Each word below is the wrapper's own word, so it is read as a word and never as part of a longer token: `\b` alone
# let a file name carry it, and any annotation naming such a file called the job cut short. 2026-11-22,
# cmuxterm-hq eb73df0c's 'go vet + go test' (job 137452468531) was refused as cut short because actions/checkout
# annotated `##[error]error: Path 'docs/handbook/stalled-work-nobody-moves.md' not uptodate; will not remove from
# working tree.` -- `\bstalled` inside that path -- while the job ran five more minutes and ended in a plain
# `FAIL\tcmuxterm-hq/build-fleet/cmd/controller`, a failure the comparison can name. A word in a path or inside a
# longer identifier (stalled-work..., TestTimeout, timeouts.go) is not that word.
TOKEN_BEFORE, TOKEN_AFTER = r"(?<![\w./-])", r"(?![\w-])"
TRUNCATED = re.compile(r"^(?:##\[error\]|::error[^:]*::)\s*(?:no \"Test run with\" summary line|"
                       r"swift test ended early|reported fewer tests than it ran|swift test stuck|"
                       r".*" + TOKEN_BEFORE + r"never finished" + TOKEN_AFTER + r"|"
                       r"The job running on runner .* has exceeded the maximum execution time|"
                       r"The operation was canceled|.*\blog (?:is|was) truncated|"
                       # the hang watchdog (hung_test_watchdog.py) and run_with_timeout.py
                       r".*" + TOKEN_BEFORE + r"(?:timed out after|made no progress|stopped by SIG[A-Z]+|stalled|"
                       r"[Hh]ung test|[Cc]ancelled test|[Tt]imeout)" + TOKEN_AFTER + r")|"
                       r"^This log was truncated", re.I)
# package-test-lane.sh suite: a suite the lane named whose tests did not run (all skipped, or skipped for a missing
# same-tree cmux-tui) is no result: never a base red, whatever the base shows.
NO_RESULT = re.compile(r"^(?:##\[error\]|::error[^:]*::)\s*.*\brequired tests did not run\b")
# scripts/ci/run-webviews-tests.sh: one `START file` and one `PASS|FAIL|TIMEOUT file ...` line per Bun test file.
# A TIMEOUT is a file the wrapper killed at its hard limit: cut short. Bun's own panic is a crash.
BUN_STARTED = re.compile(r"^START (\S+\.[cm]?[jt]sx?) \(hard limit")
BUN_RESULT = re.compile(r"^(PASS|FAIL|TIMEOUT) (\S+\.[cm]?[jt]sx?)(?: |$)")
BUN_PANIC = re.compile(r"^(?:panic\((?:main thread|thread \d+)\)|oh no: Bun has crashed)")
# The shell self-test keeps a Swift crash report and its `signal 5` fixture in source lines.
SWIFT_TEST_SUMMARY_FIXTURE = re.compile(r"swift-test-summary\.test\.sh:\d+:")
# `bun test` itself (a raw run, or a file's log inside run-webviews-tests.sh): a header per file (`::group::FILE:` in
# Actions, which the job log shows as `##[group]FILE:`), a `(pass)` or `(fail) <describe> > <test> [1.23ms]` line per
# test, the failure's `error:` printed above its line and a timeout note below it, a closing recap of the failures
# (`N tests failed:`, with no headers) and the ` N pass` / ` N fail` counts that end each run.
BUN_FILE = re.compile(r"^(?:##\[group\]|::group::)?(\S+\.(?:test|spec)\.[cm]?[jt]sx?):$")
# A header's path from wherever bun ran (the repo root, the package, `./`): relative to its package, as
# webviews_test_results.py names it.
BUN_PACKAGE = re.compile(r"^(?:\./)*(?:\S*?/)?(?:webviews|web)/|^(?:\./)+")
BUN_ABSOLUTE = re.compile(r"(?<![\w.])/[^\s'\"()]*?/(?:webviews|web)/")
BUN_RUN = re.compile(r"^bun test v\d")
# run-step-table.sh's note on a step it stops once a blocking step failed: a bun run in that step was cut short by
# the table, not by the tests (pr pipeline / linux of manaflow-ai/cmux#76036, run 48442231927: overflow-memory-floor
# failed and web-tests-affected's bun run was stopped mid-file; the judge read "printed no summary" as its own red).
STEP_STOPPED = re.compile(r"^##\[notice\]step (\S+) stopped: blocking step (\S+) failed \(fail-fast\)")
STEP_GROUP = re.compile(r"^##\[group\]([\w.-]+)$")  # a step table step's group; a bun file's group has a path
# What killed a run that printed no summary, when its step said: a signal, the OOM killer, a shell's 128+N exit.
RUN_KILLED = re.compile(r"\b(?:Killed|Segmentation fault|Bus error|Aborted|[Oo]ut of memory|oom[- ]kill\w*|"
                        r"SIG(?:KILL|TERM|SEGV|ABRT|BUS|INT)|signal \d+|(?:exited|exit code|exit status) 1(?:3[4-9]|4[0-3]))\b")
BUN_TEST = re.compile(r"^\((pass|fail)\) (.+?)(?: \[[0-9.]+m?s\])?$")
# A stack frame of the failure: `at <anonymous> (/abs/webviews/test/x.test.ts:12:5)`.
BUN_AT = re.compile(r"^\s*at .*?\(?(\S+\.[cm]?[jt]sx?):(\d+):\d+\)?$")
# A failure's headline: `error: ...` (an assertion or a thrown Error), or a native exception bun prints by its class
# (`TypeError: ...`, `ReferenceError: ...`), kept with that class.
BUN_ERROR = re.compile(r"^(?:error: (.+)|((?:[A-Z]\w*)?Error(?: \[[\w-]+\])?: .+))$")
BUN_RULE = re.compile(r"^-{5,}$")  # the rules around an unhandled error
BUN_TIMED_OUT = re.compile(r"^\s*\^ this test timed out after (\d+)ms")
BUN_UNHANDLED = re.compile(r"^# Unhandled error between tests")
BUN_RECAP = re.compile(r"^\d+ tests? failed:$")
BUN_COUNT = re.compile(r"^\s*\d+ fail$")
RUN_STARTED = re.compile(r"^◇ Test run started\.")
RUN_ENDED = re.compile(r"^[✔✘━] Test run with \d+ tests?")
RUN_COUNT = re.compile(r"^[✔✘━] Test run with (\d{1,9}) tests?")
# A unittest run (verbose `name (module.Class...) ... ok` lines, or a FAIL/ERROR block) ends with `Ran N tests`.
UNITTEST_LINE = re.compile(r"^(?:FAIL|ERROR): \w+ \([\w.]+\)|^\w+ \([\w.]+\)(?: \.\.\.|$)")
# A Python assertion's message (`AssertionError: 'x' unexpectedly found in '<a whole file>'`) quotes what the test
# compared, so the crash words in it are that text's, never the process dying (cmux#76419, run 47811592468: a
# test_ci_pr_runner_pool assertion printed .github/workflows/ci-macos.yml, whose comment quotes SwiftPM's "Exited with
# unexpected signal code N", and land-judge refused a normal exit 1 as "the test process crashed (no signal named)").
ASSERTION_MESSAGE = re.compile(r"^\s*(?:\w+\.)*AssertionError: ")
UNITTEST_PENDING = re.compile(r"^\w+ \([\w.]+\) \.\.\. (?!\s*(?:ok|FAIL|ERROR|skipped\b.*|expected failure|unexpected success)\s*$)")
UNITTEST_VERDICT = re.compile(r"(?: \.\.\. |^\s+)?(?:ok|FAIL|ERROR|skipped\b.*|expected failure|unexpected success)\s*$")
XC_SUITE_STARTED = re.compile(r"^\s*Test Suite '.+' started at ")
XC_SUITE_ENDED = re.compile(r"^\s*Test Suite '.+' (?:passed|failed) at ")
SUITE_STARTED = re.compile(r"^◇ Suite (.+?) started\.")
# Known-issue suites use the same ━ completion marker as their tests and run summary.
SUITE_ENDED = re.compile(r"^[✔✘━] Suite (.+?) (?:passed|failed)\b")
# Swift Testing's start line, for naming the test a crash stack runs.
STARTED = re.compile(r"◇ Test (?:case passing .+? to )?(\w+)\((.*?)\) started\.")
# A test's end (Swift Testing; a case of a parameterized test ends with its test), and XCTest's start and end.
# ━ is a test that passed with a known issue (withKnownIssue): it finished.
FINISHED = re.compile(r"[✔✘━] Test (\w+)\(.*?\)(?: with \d+ test cases?)? (?:passed|failed)\b")
# A pass whose line another stream cut into: Swift Testing prints ✔ only for a test that passed, so
# "✔ Test aFailureNothingRetriesShowsAtOnceswift runtime: backtrace-on-crash ..." (run 41665450504, the helper killed
# with the rest of the line unwritten) is that test's pass. spliced_pass matches a started name followed by anything
# but more of a test name and its "(": foo is not taken for fooBar().
def spliced_pass(name: str, text: str) -> bool:
    return re.search(rf"✔ Test {re.escape(name)}(?!\w*\()", text) is not None


XC_STARTED = re.compile(r"Test Case '-\[(\S+ \S+)\]' started")
XC_FINISHED = re.compile(r"Test Case '-\[(\S+ \S+)\]' (?:passed|failed|skipped)")
CARGO_RUNNING = re.compile(r"^running \d+ tests?$")
# A failed cargo test's captured output opens with `---- NAME stdout ----` (or stderr) and runs to the next such header
# or the binary's `failures:` / `test result:` lines; each panic in it is `thread 'NAME' (TID) panicked at
# FILE:LINE:COL:` (Rust 1.73+; the thread id since 1.88) or `panicked at 'MESSAGE', FILE:LINE:COL` (older).
CARGO_OUTPUT = re.compile(r"^---- (\S+) std(?:out|err) ----$")
CARGO_PANIC = re.compile(r"^thread '[^']*'(?: \(\d+\))? panicked at (?:'.*', )?(\S+?:\d+:\d+):?$")
MANGLED = re.compile(r"\$s([0-9]+)(\w+)")
DIGITS = "0123456789"
LETTERS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"


# Plain classes, not dataclasses: consumers load this file with exec or importlib without registering it in
# sys.modules, where a dataclass's string annotations cannot be resolved.
class Result:
    """What one job log says about its tests: ran, failed (names), messages (a failed name's error, where the log
    prints one), crashes ("<who> crashed (signal N)") and truncated (why the per-test results are incomplete)."""

    def __init__(self):
        self.ran = False
        self.failed: set = set()
        self.passed: set = set()
        self.messages: dict = {}
        # A Swift Testing failure's issue files (ISSUE_SITE): {'"a name"': {"ATests.swift"}}. Empty for a test
        # whose name already says its suite (`a()`, `Suite.test()`), and for a log that prints no issue line.
        self.sites: dict = {}
        # A unittest failure's offender units (offender_units): {"test_x (m.C.test_x)": {"tests/a.py"}}, the files and
        # lint ids its message lists; an empty set for a failure whose message names none.
        self.units: dict = {}
        self.crashes: list = []
        self.truncated: list = []
        # The runner lines that report more failures than its parsers name (unnamed_failures): with any, no failure of
        # this log can be told from another, so its per-test results are not whole and a reason says so in truncated
        # (read(); #41222's review F1: one reading every consumer goes through, never a check per consumer).
        self.unnamed: list = []
        # read_bun's failures, each once per result that failed it (a `(fail)` line, an unhandled error): a test that
        # fails twice is not one that fails once (failed_tests).
        self.counts: Counter = Counter()
        # (step, attempt, kind, what) of each record read_bun kept: every bun failure and unnamed marker carries the step
        # (its index among the steps read) and the attempt there that made it, so no reader can mix two of them up.
        self.records: list = []


class Verdict:
    """own: the head's own red. reasons: why (first the crashes, then truncation, then the new failures).
    shared: failing tests the base fails too."""

    def __init__(self, own: bool, reasons: list, shared: list = (), units_new: dict | None = None):
        self.own, self.reasons, self.shared = own, reasons, list(shared)
        # A failing test the base fails too, here with offender units the base's message does not list: {name: units}.
        self.units_new = dict(units_new or {})


# A step table line that ends the step being read: the next step's group or stop note, or the runner's verdict lines.
STEP_TABLE_EDGE = re.compile(r"^##\[group\][\w.-]+$|^##\[notice\]step \S+ |^##\[error\]step \S+ |^##\[error\]Process completed")


def fail_fast_stopped(lines: list[str]) -> set[int]:
    """Indices of LINES inside a step table step that fail-fast stopped (STEP_STOPPED, then that step's group, up to
    the next step's group or the runner's verdict lines). A run cut off there was stopped because another, blocking
    step failed: that step is the job's red, judged by itself, so the cut-off run is no truncation of its own.
    cmux#79578 at cd02ac5d (job 149534467850, 2026-12-10): ci-group-guards failed, fail-fast stopped
    shell-guards-reading-changes inside tests/test_ci_r2_upload_python.sh's unittest run, and the job was refused as
    "a unittest run printed no `Ran N tests` line" though every failure it named was a base red."""
    inside, note, stopped = set(), None, False
    for index, text in enumerate(lines):
        if match := STEP_STOPPED.match(text):
            note, stopped = match.group(1), False
            continue
        if match := STEP_GROUP.match(text):
            stopped, note = match.group(1) == note, None
        elif STEP_TABLE_EDGE.match(text):
            stopped = False
        if stopped:
            inside.add(index)
    return inside


def echoed(lines: list[str]) -> set[int]:
    """The indexes of LINES (one per line of the log, timestamps and colours removed) that are the runner's echo of a
    step (ECHO_START): its source, never its output."""
    found: set[int] = set()
    at = 0
    while at < len(lines):
        if ECHO_START.match(lines[at]):
            end = next((n for n in range(at + 1, len(lines)) if GROUP_EDGE.match(lines[n])), None)
            first = None if end is None else next(
                (n for n in range(at + 1, end) if ECHO_SETTINGS.match(lines[n])), None)
            if (first is not None and lines[end].startswith("##[endgroup]")
                    and all(ECHO_SETTINGS.match(lines[n]) or ECHO_VALUE.match(lines[n]) for n in range(first, end))):
                found.update(range(at, end + 1))
                at = end + 1
                continue
        at += 1
    return found


def passed_steps(lines: list[str], skip: set[int] | None = None) -> set[int]:
    """The indexes of LINES (log_lines) inside a step that passed: from a step's echo (echoed) to the next step's, with
    no error line between. The last step (no step after it) never passed: it may be the one that died."""
    skip = echoed(lines) if skip is None else skip
    starts = [n for n in sorted(skip) if ECHO_START.match(lines[n])]
    found: set[int] = set()
    for start, end in zip(starts, starts[1:]):
        if not any(STEP_ERROR.match(lines[n]) for n in range(start, end) if n not in skip):
            found.update(range(start, end))
    return found


# Tokens that differ run to run in the same error (2026-11-04: the same release-notary red on a PR and on the base
# named /tmp/tmp.Pw5bL0wmeb on one side and another mktemp name on the other). volatile() masks them before two
# errors are compared; it never decides on its own that a red is the base's, only that two lines say the same thing.
# A temp dir named for its run: mktemp's tmp.XXXXXXXXXX and Python's tmpXXXXXXXX under /tmp or $RUNNER_TEMP, a UUID
# under $RUNNER_TEMP, macOS's /var/folders/XX/YYYY/T root; the runner's checkout root; an ISO time. Only names shaped
# like these: /tmp/release-notes.md and /tmp/appcast.xml stay two errors. Numbers are left to the caller
# (base_red_excuse masks every digit of an error line; a test's message keeps its numbers, so a timing or count
# that changed is still a different failure). Hex ids and UUIDs outside a temp dir are compared as they are: a
# missing artifact deadbeef1 is not a missing artifact abcdef12 (base_red_excuse's mask_shas masks only commit shas
# for the same reason).
_TEMP_ROOT = r"(?:(?<![\w.])/tmp|(?:/[^/\s'\"]+)*/_temp)"
_TEMP_NAME = (r"(?:tmp\.[A-Za-z0-9]{6,}|tmp[a-z0-9_]{8}|"
              r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})(?![\w-])")
VOLATILE = (
    (re.compile(r"(?:/private)?/var/folders/[^/\s'\"]+/[^/\s'\"]+/T(?=/|\b)"), "<tmp>"),
    (re.compile(_TEMP_ROOT + "/" + _TEMP_NAME), "<tmp>"),
    (re.compile(r"(?:/[^/\s'\"]+)*/_temp(?=/)"), "<runner-temp>"),
    (re.compile(r"(?:/home/runner/work|(?:/[^/\s'\"]+)*/_work)/[^/\s'\"]+/[^/\s'\"]+(?=/)"), "<workspace>"),
    (re.compile(r"\b\d{4}-\d\d-\d\d[T ]\d\d:\d\d(?::\d\d(?:[.,]\d+)?)?(?:Z|[+-]\d\d:?\d\d)?"), "<time>"),
)


def volatile(text: str) -> str:
    """TEXT with its run-to-run tokens masked (VOLATILE), for comparing one error with another."""
    for pattern, mask in VOLATILE:
        text = pattern.sub(mask, text)
    return text


def same_error(head: str | None, base: str | None) -> bool:
    """Whether two printed errors say the same thing once their run-to-run tokens are masked."""
    return bool(head) and bool(base) and volatile(head) == volatile(base)


def plain(log: str) -> str:
    """LOG without its terminal escapes (ANSI): what a log reader hands every parser (#41329's review F2: a summary
    matched on the raw line missed `\x1b[31mFAILED\x1b[0m`)."""
    return ANSI.sub("", log)


def log_lines(log: str) -> list[str]:
    """Every line of a job log with its timestamp and colours removed, the runner's step echoes included."""
    # Swift Testing prefixes some event lines with a zero-width space (U+200B) when another writer's output
    # shares the stream ("\u200b✔ Suite \"x\" passed"); left in, the anchored suite patterns miss the line and
    # a suite that passed reads as never finished (https://github.com/manaflow-ai/cmux/pull/35296).
    return [STAMP.sub("", ANSI.sub("", line)).lstrip("\u200b").rstrip() for line in log.splitlines()]


def lines_of(log: str) -> list[str]:
    """What the job's steps printed: log_lines without the runner's echo of each step's script (echoed)."""
    lines = log_lines(log)
    skip = echoed(lines)
    return [text for n, text in enumerate(lines) if n not in skip]


class Steps(str):
    """A log already split into its steps' sections (a FailedView's text: base_red_excuse.failed_view placed each
    section and judged it failed). Its text is the sections joined, so any reader of a str reads it; the readers of
    steps (step_sections) read each section as one step and never judge pass or fail again on it (#41329's review
    follow-up F3: the joined failed sections were split by their echoes again, a failed section with no `##[error]`
    read as passing, and its unnamed bun count went)."""
    sections: tuple

    def __new__(cls, sections):
        made = super().__new__(cls, "\n".join(sections))
        made.sections = tuple(sections)
        return made


def step_sections(log: str) -> list[tuple[bool, list[str]]]:
    """(whether a step that passed printed it, its lines_of) of each step of LOG, in order; the lines before the first
    step's echo are a section of their own. A Steps text is read as it was split: each section a step, none passed."""
    if isinstance(log, Steps):
        return [(False, lines_of(section)) for section in log.sections]
    lines = log_lines(log)
    skip = echoed(lines)
    passed = passed_steps(lines, skip)
    found: list[tuple[bool, list[str]]] = [(False, [])]
    for n, text in enumerate(lines):
        if n in skip:
            if ECHO_START.match(text):
                found.append((n in passed, []))
            continue
        found[-1][1].append(text)
    return found


def unjudged(log: str) -> Steps:
    """LOG split into its steps at each step's echo, none judged passed: a log whose lines no reader could place on
    its steps (base_red_excuse's UNPLACED) has no step known to have passed, so every step's lines are read, each
    as its own step (#41329's review follow-up F3)."""
    raw = log.splitlines()
    lines = log_lines(log)
    starts = [n for n in sorted(echoed(lines)) if ECHO_START.match(lines[n])]
    bounds = [0] + starts + [len(raw)]
    return Steps(["\n".join(raw[a:b]) for a, b in zip(bounds, bounds[1:]) if b > a])


def step_lines(log: str) -> list[tuple[bool, str]]:
    """lines_of, each with whether a step that passed printed it (step_sections)."""
    return [(passing, text) for passing, section in step_sections(log) for text in section]


def red_steps(log: str) -> list[list[str]]:
    """The lines of each step of LOG that did not pass (step_sections)."""
    return [section for passing, section in step_sections(log) if not passing]


def red_lines(log: str) -> list[str]:
    """What the job's steps that did not pass printed: lines_of without every line of a step that passed. The source
    every reader of a red's tests reads (parse_log, failed_in), so no reader sees a passing step's lines (#41244's
    review F1 at 0a9fdca7: read_bun was handed them before the filter, and a filter inside each reader left the next
    reader to skip it)."""
    return [text for section in red_steps(log) for text in section]


# A crash-class rule's failure line (cmux-next-crash-class.yml; crash_class_fast_gate.py lists the prefixes):
# `objc-selectors: <file>:<line>: super.<sel> (<Class> call:<sel>/<n>): probe needed; run ...` and
# `cef-objc-contract: <detail>`. The rule is a named failure the way a test is, so a base red there is excused.
CRASH_RULES = ("objc-selectors", "cef-objc-contract")
CRASH_RULE = re.compile(r"^(?:##\[error\])?(" + "|".join(CRASH_RULES) + r"): (.+?)\s*$")
CRASH_RULE_SITE = re.compile(r"^(\S+?:\d+): (.+?)(?:: probe needed.*|; .*)?$")


def crash_rule_failure(text: str) -> str | None:
    """The failure key of a crash-class rule line: `rule file:line detail` (rule, site, selector) when the line
    carries a site, else `rule detail`; the trailing advice (`probe needed; run ...`) is not part of the key."""
    if not (match := CRASH_RULE.match(text)):
        return None
    rule, detail = match.groups()
    if site := CRASH_RULE_SITE.match(detail):
        return f"{rule} {site.group(1)} {site.group(2)}"
    return f"{rule} {detail}"


def is_crash_rule_failure(name: str) -> bool:
    """Whether a failure name came from crash_rule_failure (a rule line, not a test)."""
    return name.split(" ", 1)[0] in CRASH_RULES


# A check script's failure line that names what failed, read as a named failure the way a crash-class rule's is
# (2026-11-11, cmux#41205 at ba8ff399): scripts/cmux-next/check-spawn-owner.py prints one line per file over its
# baseline, `check-spawn-owner: PATH has N spawn line(s) with no owner (a new file|baseline M).`, and no test name,
# so a base red there had no identity to compare. The key is the whole line's content: the file, its count, its row.
CHECK_RULES = ("check-spawn-owner",)
CHECK_RULE_LINE = (r"(check-spawn-owner): (cmux-tui/crates/[\w.+-]+/\S+\.rs) has (\d+) spawn line\(s\) with no owner "
                   r"\((a new file|baseline \d+)\)\.")
CHECK_RULE = re.compile(rf"^(?:##\[error\])?{CHECK_RULE_LINE}$")
# The same line quoted after a test's assertion (`AssertionError: 1 != 0 : check-spawn-owner: ...`).
CHECK_RULE_QUOTED = re.compile(rf"(?:^|: ){CHECK_RULE_LINE}$")


def check_rule_key(match: re.Match) -> str:
    rule, path, count, row = match.groups()
    return f"{rule} {path}: {count} spawn line(s) with no owner ({row})"


def check_rule_failure(text: str) -> str | None:
    """The failure key of a check rule's own line (CHECK_RULE), at the start of the line; None for any other line."""
    return check_rule_key(match) if (match := CHECK_RULE.match(text)) else None


def is_rule_failure(name: str) -> bool:
    """Whether a failure name is a rule's line (a crash-class rule or a check rule), not a test's."""
    return name.split(" ", 1)[0] in CRASH_RULES + CHECK_RULES


def _line_failed_names(text: str) -> list[str]:
    """The failing test and rule names matched on a single outer line (failed_names / failed_tests)."""
    names: list[str] = []
    if "✘ Test " in text and (match := FAILED[0].search(text)):
        names.append(match.group(1))
    if "Test Case '-[" in text and (match := FAILED[1].search(text)):
        names.append(match.group(1))
    if text.startswith("test ") and " ... FAILED" in text and (match := FAILED[2].search(text)):
        names.append(match.group(1))
    if text.startswith(("FAIL: ", "ERROR: ")) and (match := FAILED[3].search(text)):
        names.append(match.group(1))
    if text.startswith("FAILED ") and (match := FAILED[4].search(text)):
        names.append(match.group(1))
    if text.startswith("not ok ") and (match := FAILED[5].search(text)):
        names.append(match.group(1))
    if "FAIL" in text:
        if match := FAILED[6].search(text):
            names.append(match.group(1))
        if "--- FAIL: " in text and (match := FAILED[7].search(text)):
            names.append(match.group(1))
    rule = crash_rule_failure(text) if ("objc-selectors:" in text or "cef-objc-contract:" in text) else None
    if rule is None and "check-spawn-owner:" in text:
        rule = check_rule_failure(text)
    if rule:
        names.append(rule)
    if "✘ Suite " in text and (match := SUITE_FAILED.search(text)):
        names.append(match.group(1).strip('"'))
    if text.startswith("FAILED: ") and (match := XCRESULT_FAILED.match(text)):
        names.append(f"{match.group(1)}.{match.group(2)}")
    return names


def failed_names(lines: list[str]) -> set[str]:
    """The failing tests LINES name: each FAILED pattern's, an xcresult `FAILED:` line's and the names under
    xcodebuild's `Failing tests:` (XCRESULT_FAILED). LINES are a step's output (lines_of), never its echoed script; what
    a failed cargo test printed is not read (cargo_captured)."""
    found: set[str] = set()
    listing = False
    outer = outer_lines(lines)
    for text in outer:
        if text.startswith(TAP_MARKER):
            continue  # structured diagnostics are data, never another raw failure/runtime line
        if listing:
            if match := XCODEBUILD_FAILED.match(text):
                found.add(match.group(1))
                continue
            listing = False
        if text.strip() == XCODEBUILD_FAILING:
            listing = True
            continue
        found.update(_line_failed_names(text))
    found.update(go_timeouts(outer))
    found.update(go_build_failures(outer))
    return found


# A cargo test binary's run, as libtest prints it: `running N tests`, one `test NAME ... ok|FAILED|ignored` line per
# test, then (when any failed) a `failures:` section: each failed test's captured output under a `---- NAME stdout
# ----` header, then the closing list (`failures:`, one `    NAME` line per failed test, a blank line) and the run's
# `test result:` summary. What a test printed is its own output, not the harness's: a test that re-execs its own
# binary with a filter (acpmux's linux_sandbox::bwrap tests) prints a whole nested run there, `test X ... FAILED`,
# `failures:` and `test result: FAILED. 0 passed; 1 failed; ...` included. Read as the job's, that nested summary
# took the cargo since-count and the run's real summary (`6795 passed; 11 failed`) was compared against nothing, so a
# red identical to base's read as unnamed and could never be excused (2026-11-22, cmux run 45048355800, `acpmux tests
# (lib, hub_integration)`). cargo_captured finds each run's own summary structurally: the last `test result:` line
# before the next cargo or step boundary whose closing list names exactly the tests the run's own `test NAME ...
# FAILED` lines (those before its `failures:` section) named. A run with no such summary (cut short, or a list and
# FAILED lines that disagree) hides nothing, so it reads as before and an unnamed count there still refuses.
CARGO_FAILURES_HEADER = "failures:"
CARGO_FAILURE_NAME = re.compile(r"^ {4}(\S+)$")
CARGO_RUN_END = re.compile(r"^\s+(?:Running|Doc-tests) \S|^error: test failed\b|^##\[")


def _cargo_closing_lists(lines: list[str]) -> tuple[list[int], dict]:
    """Each line's boundary segment (CARGO_RUN_END starts a new one), and per (segment, the names its closing list
    names) the `failures:` header index of the last summary there with that closing list (cargo_captured). One pass:
    each summary walks back over its own blank and `    NAME` lines only, so a log of many runs stays linear."""
    segments: list[int] = []
    segment = 0
    last: dict = {}
    for n, text in enumerate(lines):
        if CARGO_RUN_END.match(text):
            segment += 1
        segments.append(segment)
        if not FAILURE_MARKERS[0].match(text):
            continue
        k = n - 1
        while k >= 0 and not lines[k].strip():
            k -= 1
        names = set()
        while k >= 0 and (match := CARGO_FAILURE_NAME.match(lines[k])):
            names.add(match.group(1))
            k -= 1
        if names and k >= 0 and lines[k] == CARGO_FAILURES_HEADER and segments[k] == segment:
            last[(segment, frozenset(names))] = k
    return segments, last


def cargo_captured(lines: list[str]) -> set[int]:
    """The indices of LINES (lines_of) that are a failed cargo test's captured output: the lines of a run's
    `failures:` section before its closing list (see above), which no failure reader counts as the job's."""
    if CARGO_FAILURES_HEADER not in lines:
        return set()
    segments, last = _cargo_closing_lists(lines)
    hidden: set[int] = set()
    failed: set[str] = set()
    n = 0
    while n < len(lines):
        text = lines[n]
        if CARGO_RUNNING.match(text) or CARGO_RUN_END.match(text):
            failed = set()
        elif match := FAILED[2].search(text):
            failed.add(match.group(1))
        elif text == CARGO_FAILURES_HEADER and failed:
            closing = last.get((segments[n], frozenset(failed)))
            if closing is not None and closing >= n:
                hidden.update(range(n + 1, closing))
                failed = set()
                n = closing + 1
                continue
        n += 1
    return hidden


def outer_lines(lines: list[str]) -> list[str]:
    """LINES without what a failed cargo test printed (cargo_captured)."""
    hidden = cargo_captured(lines)
    return [text for n, text in enumerate(lines) if n not in hidden] if hidden else lines


# A runner's own word that tests failed, whatever names them: a whole-log comparison (base_red_excuse.py's unplaced
# one) that reads such a line and no failing test from the same runner has nothing to tell one failure from another,
# so it must not stand (cmux#41158's review F1: two different bun failures, no name read, the same `expect()`
# headline, were one red). Bun's (its ` N fail` count, the wrapper's `FAIL file` line, a `(fail)` result) are told
# apart from the others, whose names failed_names reads.
BUN_FAILED_COUNT = re.compile(r"^\s*[1-9]\d* fail$")
FAILURE_MARKERS = (
    re.compile(r"^test result: FAILED\."),  # cargo test
    re.compile(r"^FAILED \((?:failures|errors)=\d"),  # unittest
    re.compile(r"^=+ .*\b\d+ failed\b.*=+$"),  # pytest
    re.compile(r"Executed \d+ tests?, with [1-9]\d* failures?"),  # XCTest
    re.compile(r"^✘ Test run with \d+ tests?\b.*\bfailed\b"),  # Swift Testing
)
# Each runner's reported failure total, where its summary counts what failed_names names one line per (#41166's
# review F2: a log with one parsed name and one unparsed failure counted as fully identified, since an unnamed failure
# was recorded only when no name at all was read). Per runner, cumulatively over the step: each summary's total is
# drawn from the names that runner printed which no earlier summary of its accounted for, so a step with several
# summaries is judged on the sum of its totals against the union of its names (runner_unnamed says why), while a
# summary reporting more than its runner has left over is still unnamed:
# - cargo `test result: FAILED. X passed; N failed;` per test binary, against its `test NAME ... FAILED` lines;
# - unittest `FAILED (failures=N, errors=M, unexpected successes=K)` (each a test or subtest, none of them named by
#   anything but a `FAIL:` / `ERROR:` line; an unexpected success is named by none), against those lines;
# - pytest's closing `N failed, M error(s)` (`rerun`s are attempts, never counted), against its `FAILED a::b` lines
#   (an `ERROR a::b` is named by none);
# - Swift Testing's `Test run with ... with N issues` (less `including K known issues`): its summary counts issues,
#   never tests, and each issue prints one `✘ Test|Suite X recorded an issue` line, which are counted;
# - bun's ` N fail` per invocation (the wrapper's retry is its own invocation), against the failures read_bun keeps
#   from that invocation: each `(fail)` result and unhandled error, and each recap `(fail)` line that names one no
#   result did. Never against the recap's lines: two recap lines of one title are one identity once read_bun reads
#   them, so `2 fail` beside them names one failure (#41222's review F1). An attempt the wrapper's retry supersedes
#   is dropped with its count, as read_bun drops its failures (#41222's review F2).
# XCTest's `Executed N tests, with M failures` counts assertion failures, once per enclosing suite as well, so no total
# of its can be set against names: an XCTest summary is unnamed only when nothing XCTest (`Test Case '-[...]' failed`,
# an xcresult `FAILED:` line, xcodebuild's `Failing tests:` list) named a failure; likewise a summary line whose count
# cannot be read.
CARGO_FAILED_TOTAL = re.compile(r"^test result: FAILED\. \d+ passed; (\d+) failed\b")
# cargo's closing list, right above its summary: `failures:`, then each failing test indented four spaces. It names
# what the summary counts even where a test ran a nested `cargo test` of itself, whose own `running 1 test` ... `test
# result:` printed inside the parent's output and took the parent's `... FAILED` lines as its own (cmux#50445 at
# fb4bd6c4, run 45036997271: bwrap's real_second_home_mount_hides_denied_names re-ran itself, and acpmux's lib
# summary `12 failed` read as naming none though its list named all 12).
CARGO_LISTED = re.compile(r"^    (\S+)$")
UNITTEST_FAILED_TOTAL = re.compile(r"^FAILED \(([^)]*)\)$")
UNITTEST_COUNTED = re.compile(r"\b(failures|errors|unexpected successes)=(\d+)")
PYTEST_TOTAL = re.compile(r"^=+ (.*?) =+$")
PYTEST_COUNTED = re.compile(r"\b(\d+) (failed|errors?)\b")
SWIFT_ISSUES = re.compile(r"^✘ Test run with \d+ tests?\b.*\bwith (\d+) issues?\b(?:.*?\bincluding (\d+) known issues?)?")
SWIFT_ISSUE_LINE = re.compile(r"✘ (?:Test|Suite) .* recorded an issue\b")
# A failed test's closing line names the test (FAILED[0] reads it, a parametrised test's too) and counts its issues; those
# counts add up to the run's (2026-12-25: in 8 of the 18 runs of one full suite they did while the issue lines alone fell
# short, 5 of 10 in one run: a parametrised test's, or a line lost to the test process's own output). The issue lines alone
# called such a red "not whole". The totals speak only when they are the run's count exactly, each closing line once: one
# printed twice, or any other sum, leaves the issue lines to decide.
SWIFT_TEST_TOTAL = re.compile(r"✘ Test (?!run with )(?:\"[^\"\n]*\"|[^✘\n]+?\)) (?:with \d+ test cases? )?failed after \S+ seconds"
                              r" with (\d+) issues?\b(?:[^✘\n]*?\bincluding (\d+) known issues?)?")


def unnamed_failures(lines: list[str], steps: list[list[str]] | None = None) -> list[str]:
    """The runner lines of LINES (a step's output, lines_of) that report more failures than that runner's lines name
    (see above), each summary against the names its runner printed that no earlier summary of its accounted for, so
    the step is judged on the sum of its summaries: a failure no parser names, which no comparison can tell from
    another."""
    bun = Result()
    read_bun(lines, bun, steps)
    return runner_unnamed(lines) + bun.unnamed


UNNAMED_WHY = "its log reports more failing tests than it names"


def unnamed_why(unnamed: list[str]) -> str:
    """The truncated reason read() gives a log with UNNAMED failures (unnamed_failures)."""
    return f"{UNNAMED_WHY} ({unnamed[0][:200]}), so no failure can be told from another"


def runner_unnamed(lines: list[str], _outer: list[str] | None = None) -> list[str]:
    """unnamed_failures of every runner but bun, whose count read_bun sets against the identities it keeps."""
    found: list[str] = []
    since = Counter()  # per runner, named failures not yet accounted for by a summary
    swift_totals: dict[str, int] = {}  # the run's failures by their tests' closing lines (SWIFT_TEST_TOTAL), each once
    cargo_parents: list[int] = []
    xc_family = 0  # XCTest, xcresult `FAILED:` and xcodebuild listing names, anywhere in LINES
    xc_summaries: list[str] = []
    listing = False
    cargo_listed: set | None = None  # the names under cargo's last `failures:` heading, while only names follow it
    go_timeout = False  # a go test deadline panic since the last package line (go_timeouts)
    outer = outer_lines(lines) if _outer is None else _outer
    compiled: dict[str, list[str]] | None = None  # computed lazily if a go build-failed line appears
    for text in outer:  # a failed cargo test's own output is not the job's (cargo_captured)
        if text.startswith(TAP_MARKER):
            continue
        # A failed test can print a child libtest run in its captured stdout (bwrap, #46751).
        # Its summary closes only the child; the parent's named failures still await their summary.
        if text.startswith("running ") and CARGO_RUNNING.match(text):
            cargo_parents.append(since["cargo"])
            since["cargo"] = 0
        stripped = text.strip()
        if stripped == "failures:":
            cargo_listed = set()
        elif cargo_listed is not None:
            if text.startswith("    ") and (match := CARGO_LISTED.match(text)):
                cargo_listed.add(match.group(1))
            elif stripped and not (text.startswith("test result: FAILED.") and CARGO_FAILED_TOTAL.match(text)):
                cargo_listed = None
        if listing:
            if XCODEBUILD_FAILED.match(text):
                xc_family += 1
                continue
            listing = False
        if stripped == XCODEBUILD_FAILING:
            listing = True
            continue
        if "recorded an issue" in text and "✘ " in text and SWIFT_ISSUE_LINE.search(text):
            if ("✘ Test " in text and FAILED[0].search(text)) or ("✘ Suite " in text and SUITE_FAILED.search(text)):
                since["swift"] += 1
        elif "✘ Test " in text and (match := SWIFT_TEST_TOTAL.search(text)) and FAILED[0].search(text):
            swift_totals[match.group(0)] = int(match.group(1)) - int(match.group(2) or 0)
        if text.startswith("test ") and " ... FAILED" in text and FAILED[2].search(text):
            since["cargo"] += 1
        if text.startswith(("FAIL: ", "ERROR: ")) and FAILED[3].search(text):
            since["unittest"] += 1
        if text.startswith("FAILED ") and FAILED[4].search(text):
            since["pytest"] += 1
        if "--- FAIL: " in text and GO_FAILED.search(text):
            since["go"] += 1
        elif text.startswith("panic: ") and GO_TIMEOUT.match(text):
            go_timeout = True  # the package line it ends is named by it (go_timeouts)
        elif text.startswith("FAIL\t") and GO_PACKAGE_FAILED.match(text):
            # Go prints no count, so a package line draws every name since the previous one; with none it is unnamed.
            built = GO_BUILD_FAILED.match(text)
            if built and compiled is None:
                compiled = go_compile_errors(outer)
            if not since["go"] and not (go_timeout and GO_PACKAGE.match(text)) and \
                    not (built and compiled.get(built.group(1))):
                found.append(text)
            since["go"] = 0
            go_timeout = False
        elif text.startswith("ok  \t"):
            go_timeout = False
        if ("Test Case '-[" in text and FAILED[1].search(text)) or (
                text.startswith("FAILED: ") and XCRESULT_FAILED.match(text)):
            xc_family += 1
        reported, runner = None, ""
        if text.startswith("test result: FAILED.") and FAILURE_MARKERS[0].search(text):
            runner, match = "cargo", CARGO_FAILED_TOTAL.match(text)
            reported = int(match.group(1)) if match else None
            since[runner] = max(since[runner], len(cargo_listed or ()))
            cargo_listed = None
        elif text.startswith("FAILED (") and (match := UNITTEST_FAILED_TOTAL.match(text)) and (
                FAILURE_MARKERS[1].search(text) or UNITTEST_COUNTED.search(match.group(1))):
            counts = UNITTEST_COUNTED.findall(match.group(1))
            runner, reported = "unittest", sum(int(n) for _, n in counts) if counts else None
        elif text.startswith("=") and (match := PYTEST_TOTAL.match(text)) and PYTEST_COUNTED.search(match.group(1)):
            runner, reported = "pytest", sum(int(n) for n, _ in PYTEST_COUNTED.findall(match.group(1)))
        elif text.startswith("✘ Test run with ") and FAILURE_MARKERS[4].search(text):
            match = SWIFT_ISSUES.match(text)
            runner, reported = "swift", int(match.group(1)) - int(match.group(2) or 0) if match else None
            if reported is not None and reported == sum(swift_totals.values()):
                since[runner] = max(since[runner], reported)
            swift_totals = {}
        elif "Executed " in text and FAILURE_MARKERS[3].search(text):
            xc_summaries.append(text)
        if runner:
            # Cumulative, per runner, across the whole step: each summary's total is drawn from every name that
            # runner printed and no earlier summary of its has already accounted for, so a step with N summaries is
            # judged on the sum of its totals against the union of its names, never on the last summary alone. One
            # `cargo test` command over several targets prints one summary per test binary, and cargo buffers each
            # binary's block, so the blocks do not line up one-to-one with the names between two summaries: with a
            # per-summary reset, a small rerun summary (`0 passed; 1 failed; 6945 filtered out`) swallowed the 16
            # names the lib target had printed and left its own `15 failed` summary with none, which made every
            # multi-target cargo job inexcusable by arithmetic alone (cmux#50814, run 45075034049, job
            # `acpmux tests (lib, hub_integration)`). A surplus of names carries forward; a deficit never does, so a
            # failure no parser names is still unnamed at the summary that reports it (#41166's review F2). Names are
            # counted per line and never deduplicated by test name across the step, for two measured reasons. Two
            # test binaries of one invocation can each fail a test of the same path, and that is two failures. And
            # where a run does print one failure twice (nextest's `failure-output = "immediate-final"`, cmux-tui/
            # .config/nextest.toml `[profile.ci]`), it prints that failure's `test result:` summary twice as well, so
            # the duplication is symmetric and a per-line count against summed totals balances exactly; a dedupe
            # would compare one name against a total of two and refuse a one-test run
            # (tests/test_test_reds.py EveryRustStepShapeIsNamed).
            if reported is None:
                # A count that cannot be read is unnamed unless its runner has a name left unaccounted for; how many
                # it would draw is unknown, so it draws the whole pool.
                if not since[runner]:
                    found.append(text)
                since[runner] = 0
            elif reported > since[runner]:
                found.append(text)
                since[runner] = 0
            else:
                since[runner] -= reported
        if text.startswith("test result: ") and cargo_parents:
            since["cargo"] = cargo_parents.pop()
    if not xc_family:
        found.extend(xc_summaries)
    return found


def failed_tests(lines: list[str], unnamed: list | None = None, steps: list[list[str]] | None = None) -> Counter:
    """The failing tests LINES name, counted, by the one parser every reader shares: failed_names' (once per line that
    names one; an xcresult `FAILED:` line and an entry under xcodebuild's `Failing tests:` are two lines, each
    counted: cmux#41158's review F2) and read_bun's `FILE > TEST` (once per result that failed it). LINES are a
    step's output (lines_of). With UNNAMED, each runner line that reports more failures than that runner's lines name
    (unnamed_failures) is added to it."""
    counted: Counter = Counter()
    listing = False
    outer = outer_lines(lines)
    for text in outer:  # a failed cargo test's own output is not the job's (cargo_captured)
        if text.startswith(TAP_MARKER):
            continue
        if listing:
            if match := XCODEBUILD_FAILED.match(text):
                counted[match.group(1)] += 1
                continue
            listing = False
        if text.strip() == XCODEBUILD_FAILING:
            listing = True
            continue
        line_names = _line_failed_names(text)
        if len(line_names) == 1:
            counted[line_names[0]] += 1
        elif line_names:
            counted.update(set(line_names))
    counted.update(go_timeouts(outer))
    counted.update(go_build_failures(outer))
    bun = Result()
    read_bun(lines, bun, steps)  # STEPS: LINES split by step, so no bun state crosses one
    if unnamed is not None:
        unnamed.extend(runner_unnamed(lines, _outer=outer) + bun.unnamed)
    counted.update(bun.counts)
    return counted


def failed_in(log: str, unnamed: list | None = None) -> Counter:
    """failed_tests of LOG's steps that did not pass, each read as its own step (red_steps)."""
    steps = red_steps(log)
    return failed_tests([text for section in steps for text in section], unnamed, steps)


# Offender units: a lint test that fails once for every offender it finds (hq's "Skill policy tests": tests no workflow
# runs, tailscale callers, hold_fences writers) is one unittest name on the head and on a red base, so comparing names
# excused every new offender while the base was red (2026-12-09). Its message lists the offenders as paths, path:line
# or path:rule; each one is a unit, and a head unit the base does not list is the head's own red. Line numbers are
# masked (the same offender moved), and a line unittest elided (`[161 chars]`, `Diff is N characters long`) names
# none. A failure whose message names no path on either side has no units: it compares by name as before.
UNITTEST_FAILED = re.compile(r"^(?:FAIL|ERROR): (\S+ \([^)]+\)(?: .*\S)?)\s*$")
UNIT_RULE = re.compile(r"^(?:={20,}|-{20,})\s*$")
UNIT_RAN = re.compile(r"^Ran \d+ tests? in ")
UNIT_PATH = re.compile(r"(?<![\w/.-])[\w.-]*(?:/[\w.-]+)*\.(?:py|sh|bash|zsh|ya?ml|json|toml|ts|tsx|js|mjs|swift|rs|go|"
                       r"md|plist|txt|cfg|ini|service|timer|nix|rb|c|h|m|mm|cpp|hpp|kt|java)(?![\w/])")
UNIT_ELIDED = re.compile(r"\[\d+ chars\]|^Diff is \d+ characters long")
UNIT_QUOTED = re.compile(r"'([^'\n]+)'|\"([^\"\n]+)\"")
_UNITS_UNAVAILABLE: set = set()


def _unit(text: str) -> str:
    """TEXT as one offender unit: run-to-run tokens, line numbers, counts and runs of spaces masked."""
    text = volatile(text.strip().strip("[](),;"))
    text = re.sub(r"(?<=:)\d+(?=\b)", "N", text)
    text = re.sub(r"\bline \d+", "line N", text)
    # A count or a size outside a path is no offender (cmux#78767: nightly.yml at 480,169 bytes on the head and 480,086
    # on the base is one red); digits inside a path (test_v2.py) or a rule id (E501) stay.
    text = re.sub(r"(?<![\w/.-])\d[\d,._]*(?![\w/])", "N", text)
    return re.sub(r"\s+", " ", text).strip()


def line_units(text: str) -> set:
    """The offender units one message line of a failing unittest lists (offender_units)."""
    if UNIT_ELIDED.search(text):
        return set()
    text = re.sub(r"^[-+?] ", "", text)
    quoted = [one or two for one, two in UNIT_QUOTED.findall(text)]
    if found := {_unit(part) for part in quoted if UNIT_PATH.search(part)}:
        return found
    if not UNIT_PATH.search(text):
        return set()
    parts = re.split(r"[,;]\s+", text) if len(UNIT_PATH.findall(text)) > 1 else [text]
    return {_unit(part) for part in parts if UNIT_PATH.search(part)} - {""}


def offender_units(lines: list[str]) -> dict:
    """Each unittest failure's offender units in LINES (the message after its traceback): {name: set}."""
    found: dict = {}
    at = 0
    while at < len(lines):
        match = UNITTEST_FAILED.match(lines[at])
        at += 1
        if not match:
            continue
        units = found.setdefault(match.group(1), set())
        while at < len(lines) and not UNIT_RULE.match(lines[at]) and not UNITTEST_FAILED.match(lines[at]):
            at += 1
        at += 1
        frames = False
        while at < len(lines) and not (UNIT_RULE.match(lines[at]) or UNIT_RAN.match(lines[at])
                                       or UNITTEST_FAILED.match(lines[at])):
            text = lines[at]
            at += 1
            if text.startswith("Traceback (most recent call last)"):
                frames = True
                continue
            if frames and text[:1].isspace():
                continue
            frames = False
            units |= line_units(text)
    return found


def issue_sites(lines: list[str]) -> dict:
    """The files each Swift Testing failure in LINES recorded an issue in (ISSUE_SITE)."""
    found: dict = {}
    for text in lines:
        if match := ISSUE_SITE.search(text):
            found.setdefault(match.group(1), set()).add(match.group(2))
    return found


def _words(text: str, words: list[str]) -> None:
    """Swift's mangling words of a literal identifier part: runs that start at a non-digit and end before an
    uppercase letter that follows a non-uppercase one, or at `_`; two characters or more."""
    start = None
    for i in range(len(text) + 1):
        c = text[i] if i < len(text) else ""
        if start is not None and (c in ("_", "") or (c.isupper() and not text[i - 1].isupper())):
            if i - start >= 2:
                words.append(text[start:i])
            start = None
        if start is None and c and not c.isdigit() and c != "_":
            start = i


def _identifier(text: str, at: int, words: list[str]) -> tuple[str, int] | None:
    """One mangled identifier at `at` (a literal, or `0` and word substitutions): (name, end)."""
    if at >= len(text) or text[at] not in DIGITS:
        return None
    subst = text[at] == "0"
    if subst:
        at += 1
    out = ""
    while True:
        while subst and at < len(text) and text[at] in LETTERS:
            index = ord(text[at].lower()) - ord("a")
            if text[at].isupper():
                subst = False
            if index >= len(words):
                return None
            out += words[index]
            at += 1
        if at < len(text) and text[at] == "0":
            at += 1
            break
        match = re.match(r"[0-9]+", text[at:])
        if not match:
            return (out, at) if out else None
        size = int(match.group())
        at += len(match.group())
        part = text[at:at + size]
        if len(part) < size:
            return None
        _words(part, words)
        out += part
        at += size
        if not subst:
            break
    return out, at


def demangle_test(symbol: str) -> tuple[str, str] | None:
    """(type, member) from a mangled Swift symbol in a *Tests module: `$s16CmuxNextAppTests015HomeChiefRosterD0V35no
    SegmentedControlFloatsOverTheChatyyF` is ("HomeChiefRosterTests", "noSegmentedControlFloatsOverTheChat")."""
    try:
        return _demangle_test(symbol)
    except (ValueError, IndexError, OverflowError):
        return None


def _demangle_test(symbol: str) -> tuple[str, str] | None:
    match = MANGLED.match(symbol)
    if not match:
        return None
    words: list[str] = []
    module = _identifier(symbol, 2, words)
    if not module or not module[0].endswith("Tests"):
        return None
    kind = _identifier(symbol, module[1], words)
    if not kind or kind[1] >= len(symbol) or symbol[kind[1]] not in "VCO":
        return None
    member = _identifier(symbol, kind[1] + 1, words)
    return kind[0], member[0] if member else ""


def crashed_tests(stack: list[str], started: set[str]) -> list[str]:
    """`Type.test` (or `Type`) for the test frames of a crash stack: the member that is a started test names it."""
    found: list[str] = []
    types: list[str] = []
    for text in stack:
        for symbol in re.findall(r"\$s\d+\w+", text):
            name = demangle_test(symbol)
            if not name:
                continue
            kind, member = name
            if member in started:
                who = f"{kind}.{member}"
                if who not in found:
                    found.append(who)
            elif kind not in types:
                types.append(kind)
    return found or types[:1]


def signal_of(text: str) -> str | None:
    if match := SIGNAL.search(text):
        return next(group for group in match.groups() if group)
    if match := SHELL_SIGNAL.search(text):
        return SHELL_SIGNAL_NUMBERS.get(match.group(1))
    if match := re.search(r"Abort trap: (\d+)", text):
        return match.group(1)
    for name, number in SIGNAL_NAMES.items():
        if name in text:
            return number
    if re.search(r"\bAbort(?:ed|\s+trap)\b", text):
        return "6"
    return None


def bun_diagnostic(said: list, where: str = "") -> str:
    """A bun failure's error, compared across runs: its whole assertion block (the `error:` line and the Expected /
    Received lines under it) as printed, but for the checkout's path and spacing, and the test file's line it failed at.
    (The runner's own `[1.23ms]` is on the result line, never here.)"""
    said = " / ".join(" ".join(BUN_ABSOLUTE.sub("", part).split()) for part in said)
    return f"{said} at {where}" if said and where else said


def read_bun(lines: list[str], result: Result, steps: list[list[str]] | None = None) -> None:
    """`bun test`'s failures into `result`: each named `FILE > TEST` under its file's header (webviews_test_results.py's
    names), or `TEST` when the recap is all that names it, with its diagnostics (bun_diagnostic, or its timeout; every
    distinct one when the name fails more than once) as its message. An unhandled error between tests is a failure
    named by its headline, with its whole block and location as its diagnostic. Each bun invocation is whole only once
    it prints its ` N fail` count: one that started (`bun test v…`, a file header or a result) and reached the next
    invocation (`bun test v…`, the wrapper's retry) or the log's end with no count was cut short, wherever it sits in
    the log. Each ` N fail` above the failures its invocation kept goes to `result.unnamed` (unnamed_failures), as
    does the wrapper's `FAIL file` when no attempt of its step named a failure. A recap title is counted as often as
    the recap lists it, less the results of its invocation that named it (#41222's review F1 at 6719ba22).

    Every record is made in one step and one attempt and carries both (BunAttempt; Result.records): no state crosses a
    step (STEPS: each step's lines, already split; LINES alone is one step) or an attempt. An attempt is one file's
    run (run-webviews-tests.sh runs one file per process), from its `bun test v…` line, its file header or the
    wrapper's retry; the retry supersedes every earlier attempt of its file in the step, every kind of record with it:
    named failures, recap titles, unhandled errors, counts, diagnostics, passes, ` N fail` markers, and whether it
    named anything (#41222's review F2; #41329's review F1 and the follow-up: recap titles were bare names a
    `FILE > ` filter missed; a `(fail)` in one step set a global flag that hid another step's `FAIL file`). A
    cut-short attempt's note stays on purpose: a run killed before its count is never a base red. LINES hold no
    passing step's output: the caller filters at the source (red_lines)."""
    attempts: list[BunAttempt] = []
    for step, section in enumerate(steps if steps is not None else [lines]):
        _read_bun_step(section, step, attempts, result)
    kept = [attempt for attempt in attempts if not attempt.superseded]
    diagnostics: dict = {}  # name: its distinct diagnostics, over the attempts that count
    for attempt in kept:
        result.failed |= attempt.failed
        result.counts.update(attempt.counts)
        result.passed |= attempt.passed
        result.unnamed.extend(attempt.marked)
        result.records += [(attempt.step, attempt.number, "failed", name) for name in sorted(attempt.counts.elements())]
        result.records += [(attempt.step, attempt.number, "unnamed", line) for line in attempt.marked]
        for name, found in attempt.diagnostics.items():
            mine = diagnostics.setdefault(name, [])
            mine.extend(message for message in found if message not in mine)
    for attempt in kept:
        # A `FAIL file` is unnamed unless the file's last attempt that counts named a failure, in its own step only;
        # never another file's, an earlier run's (#41329's follow-up F2: a global flag let one `(fail)` name every
        # file) or another step's (cmux#41382's review F2: an earlier step's passing run of the file unnamed a later
        # step's named failure, and an earlier step's named one hid a later step's unnamed marker). A file no header
        # of its step names (run-webviews-tests.sh prints `FAIL file` and the file's results under its own group, no
        # `file:` line) is named when an attempt of its step named a failure.
        for line in attempt.fail_files:
            of = BUN_PACKAGE.sub("", BUN_RESULT.match(line).group(2))
            # The runs of the file printed before this line in its step, up to its attempt.
            runs = [other for other in kept if other.file == of and other.step == attempt.step
                    and other.number <= attempt.number]
            named = runs[-1].named if runs else any(other.named for other in kept if other.step == attempt.step)
            if not named:
                result.unnamed.append(line)
                result.records.append((attempt.step, attempt.number, "unnamed", line))
    for name, found in diagnostics.items():
        if found:
            # Like web_failures: several diagnostics for one name are all compared, none dropped, in sorted order so
            # head and base compare whatever order their runs printed them in.
            result.messages[name] = "\n--- repeated failure ---\n".join(sorted(found))


class BunAttempt:
    """One attempt's records (read_bun): made in step STEP, its NUMBER-th attempt there, of FILE ("" before a header)."""

    def __init__(self, step: int, number: int):
        self.step, self.number, self.file, self.superseded, self.named = step, number, "", False, False
        self.failed: set = set()
        self.counts: Counter = Counter()
        self.diagnostics: dict = {}
        self.passed: set = set()
        self.marked: list = []  # its ` N fail` lines that count more failures than it kept
        self.fail_files: list = []  # the wrapper's `FAIL file` lines printed after it


def _read_bun_step(lines: list[str], step: int, attempts: list, result: Result) -> None:
    """read_bun's reading of one step's LINES, its attempts appended to ATTEMPTS."""
    file, said, where, last, recap, unhandled, open_run = "", [], "", None, False, False, False
    results: Counter = Counter()  # this invocation's `(fail)` results by title (bun's `describe > test`)
    recapped: Counter = Counter()  # this invocation's recap lines by title
    kept = 0  # the failures this invocation recorded under an identity (fail, counted): what its ` N fail` must match
    block = False  # reading the assertion block under an `error:` line, up to its stack or annotation
    run_file = ""  # the file of the run that just ended, for run-webviews-tests.sh's retry
    added = None  # the diagnostic the last result line added, which its timeout note replaces
    pending = False  # an unhandled error whose block is being read: recorded when it ends
    stop_note = None  # (step, blocker) of the newest fail-fast stop note, until its step's group opens
    step_stop = None  # (step, blocker) when the step table step being read was stopped by fail-fast
    run_stop = None  # step_stop when the open bun run started
    killed = ""  # the newest line naming a signal, OOM or 128+N exit since the open run started
    mine: list[BunAttempt] = []

    def begin() -> BunAttempt:
        mine.append(BunAttempt(step, len(mine)))
        attempts.append(mine[-1])
        return mine[-1]

    begin()

    def fail(name: str, message: str, counted: bool = True) -> str | None:
        nonlocal kept
        attempt = mine[-1]
        attempt.failed.add(name)
        result.ran = True
        if counted:
            attempt.counts[name] += 1
            kept += 1
        if message and message not in attempt.diagnostics.setdefault(name, []):
            attempt.diagnostics[name].append(message)
            return message
        return None

    def flush() -> None:
        """Record the unhandled error being read, named by its headline, with its whole block as its diagnostic."""
        nonlocal pending, said, where, block
        if pending:
            headline = bun_diagnostic(said[:1])  # the checkout's path differs from run to run
            fail(f"{file} > unhandled error: {headline}" if file else f"unhandled error: {headline}",
                 bun_diagnostic(said, where))
            pending, said, where, block = False, [], "", False

    def recap_failures() -> None:
        """Each recap title as often as the recap lists it beyond its invocation's results, as `TEST` (no file)."""
        for title, listed in recapped.items():
            for _ in range(listed - results[title]):
                fail(title, "")
        results.clear()
        recapped.clear()

    def end_run(why: str) -> None:
        nonlocal open_run, killed
        if open_run and run_stop is None:
            cause = f" ({killed[:160]})" if killed else ""
            result.truncated.append(f"a bun test run printed no ` N pass` / ` N fail` summary before {why}{cause}")
        # A run the step table stopped once a blocking step failed is not cut short by its tests: that blocking step
        # is the job's red and is judged by itself, so the run adds no truncated reason (STEP_STOPPED).
        open_run, killed = False, ""

    for text in lines:
        if SWIFT_TEST_SUMMARY_FIXTURE.search(text):
            continue
        if match := STEP_STOPPED.match(text):
            stop_note = (match.group(1), match.group(2))
        elif match := STEP_GROUP.match(text):
            step_stop = stop_note if stop_note and stop_note[0] == match.group(1) else None
            stop_note = None
        elif open_run and RUN_KILLED.search(text):
            killed = text.strip()
        if BUN_RUN.match(text) or text == WEB_RETRY:
            recap_failures()
        if BUN_RUN.match(text) or BUN_FILE.match(text) or text == WEB_RETRY or BUN_TEST.match(text) or \
                BUN_UNHANDLED.match(text) or BUN_COUNT.match(text):
            flush()
        if BUN_RUN.match(text):
            end_run("the next bun test run started")
            begin()
            run_stop = step_stop
            open_run = result.ran = True  # a started run is tests, whatever the job is named
            kept = 0
        elif BUN_RECAP.match(text):
            recap, last = True, None
        elif match := BUN_FILE.match(text):
            file, said, where, last, recap, open_run = BUN_PACKAGE.sub("", match.group(1)), [], "", None, False, True
            run_file, block, result.ran = file, False, True
            if mine[-1].file and mine[-1].file != file:
                begin()  # a second file in one invocation: its own attempt
            mine[-1].file = file
        elif text == WEB_RETRY and run_file:
            end_run("the wrapper ran its file again")
            # run-webviews-tests.sh ran a red file again, alone: only that run counts (webviews_test_results.py).
            # Every earlier attempt of the file in this step goes, every kind of its records with it.
            for attempt in mine:
                if attempt.file == run_file:
                    attempt.superseded = True
            begin()
            kept = 0
        elif text == WEB_RETRY:
            begin()
            kept = 0
        elif match := BUN_TEST.match(text):
            result.ran, open_run, last = True, True, None
            name = match.group(2)
            mine[-1].named = mine[-1].named or match.group(1) == "fail"
            added = None
            if match.group(1) == "pass" and not recap:
                mine[-1].passed.add(f"{file} > {name}" if file else name)
            if match.group(1) == "fail" and not recap:
                last = f"{file} > {name}" if file else name
                added = fail(last, bun_diagnostic(said, where))
                results[name] += 1
            elif match.group(1) == "fail":
                recapped[name] += 1  # counted at the run's end (recap_failures), beyond what its results named
            said, where, block = [], "", False
        elif BUN_UNHANDLED.match(text):
            unhandled = mine[-1].named = True
        elif BUN_COUNT.match(text):
            # Its run's end, whatever block it follows: an assertion block never holds the count (unnamed_failures).
            if unhandled:
                fail(f"{file} > unhandled error" if file else "unhandled error", "")
            recap_failures()
            if int(text.split()[0]) > kept:
                mine[-1].marked.append(text)
            file, said, where, last, recap, unhandled, open_run = "", [], "", None, False, False, False
            block, kept = False, 0
        elif (match := BUN_RESULT.match(text)) and match.group(1) == "FAIL":
            mine[-1].fail_files.append(text)
        elif match := BUN_ERROR.match(text):
            headline = match.group(1) or match.group(2)
            if unhandled:
                said, where, block, pending, unhandled = [headline], "", True, True, False
            elif not said:
                said, block = [headline], True
            else:
                block = False  # a later error of the same test: the first one names it
        elif block and (text.lstrip().startswith("at ") or text.startswith(("##[error]", "::error"))
                        or BUN_RULE.match(text)):
            block = False  # the stack, GitHub's annotation repeating the block, or an unhandled error's closing rule
            if (match := BUN_AT.match(text)) and not where and BUN_PACKAGE.sub("", match.group(1)) == file:
                where = f"{file}:{match.group(2)}"
        elif block and text.strip():
            said.append(text.strip())
        elif (match := BUN_AT.match(text)) and said and not where and BUN_PACKAGE.sub("", match.group(1)) == file:
            where = f"{file}:{match.group(2)}"
        elif (match := BUN_TIMED_OUT.match(text)) and last:
            # A timeout is the test's diagnostic, whatever its run printed before bun stopped it; a repeated failure
            # of the same name keeps its own.
            if added is not None:
                mine[-1].diagnostics[last].remove(added)
            added = None
            fail(last, f"timed out after {match.group(1)}ms", counted=False)  # the same result, its diagnostic
    flush()
    recap_failures()
    end_run("the log ended")


# Each log is parsed once per process (2026-11-06, cmux#36356 at 2c9f6957). base_red_excuse.py's window compares the
# head's log with up to BASE_WINDOW base logs and re-classifies the whole window each time it grows, and classify,
# classify_any, observations and flaky_failures each read the head again: 50 reads of 6 logs. A `cmux-next daemon
# tests` log is 20 to 27 MB, about 3 s a read, so that judge spent 110 s of CPU in read() alone and land-judge's 120 s
# bound on the classifier refused the merge three times. A read depends only on the log's text and BUN, so its result
# is kept by text: each caller gets its own copy, and at most KEEP_PARSED texts are kept (the window's logs, which
# the judge holds anyway, plus the head), the oldest dropped first.
KEEP_PARSED = 16
_parsed: dict = {}


def _kept(kind: str, text: str, extra, parse):
    key = (kind, text, extra)
    if key not in _parsed:
        if len(_parsed) >= KEEP_PARSED:
            _parsed.pop(next(iter(_parsed)))
        _parsed[key] = parse()
    return copy.deepcopy(_parsed[key])


def read(log: str | None, bun: bool = True) -> Result:
    """The tests a job log ran, failed and crashed, and whether its per-test results are whole. `bun=False` leaves
    bun's own output to the caller (web_failures parses it itself). Parsed once per text (KEEP_PARSED)."""
    if not log or log.isspace():  # never kept: an unread or empty log is no work to save
        return parse_log(log, bun)
    return _kept("read", log, (bun, log.sections if isinstance(log, Steps) else None), lambda: parse_log(log, bun))


def parse_log(log: str | None, bun: bool = True) -> Result:
    """read(), uncached."""
    result = Result()
    if log is None or not log.strip():
        result.truncated.append("its log could not be read" if log is None else "its log is empty")
        return result
    # The lines once, filtered at the source (step_lines): no echo, no TAP marker, and LINES holds nothing a step that
    # passed printed. Every reader below reads LINES alone (#41244's review F1 at 0a9fdca7: read_bun was handed every
    # line before the passing-step filter, so a passing step's `(fail)` and ` 2 fail` called the whole job cut short,
    # and a filter inside each reader left the next reader to skip it). The one reader of a passing step's lines is
    # the crash scan, by rule: a segfault there is still a crash (a signal someone sent, SHELL_SIGNAL, is the step's).
    sections = [(passing, [text for text in section if not text.startswith(TAP_MARKER)])
                for passing, section in step_sections(log)]
    shown = [(passing, text) for passing, section in sections for text in section]
    lines = [text for passing, text in shown if not passing]
    started = {m.group(1) for text in lines for m in [STARTED.search(text)] if m}
    stack: list[str] = []
    signals: list[str] = []
    named: list[str] = []
    crashed = False
    console = False  # inside a vitest console block (VITEST_CONSOLE)
    unit_output = False  # inside a unittest -v test's own output (its `name (mod.Cls.name) ... ` line has no verdict yet)
    unit_passed = False  # inside a passing unit's group of a many-unit step (UNIT_PASSED)
    for passing, text in shown:
        if UNIT_EDGE.match(text):
            unit_passed = bool(UNIT_PASSED.match(text))
        if SWIFT_TEST_SUMMARY_FIXTURE.search(text):
            continue
        if VITEST_CONSOLE.match(text):
            console = True
            continue
        if console and not text.strip():
            console = False
        # unittest -v prints `test_x (m.C.test_x) ... ` and the verdict (`ok`, FAIL, ERROR, skipped) after whatever the
        # test printed, so its indented lines are that test's output: a probe quoting `crash report x.ips: EXC_BAD_ACCESS`
        # is not the process dying (hq#26226, run 45717138906 job 139565977393: four named module failures read as a
        # crash). Only the quoted-diagnostic patterns are muted; `Fatal Python error`, a signal exit and a shell kill
        # still count.
        if UNITTEST_PENDING.match(text):
            unit_output = True
        elif unit_output and not text[:1].isspace():
            unit_output = False
        elif unit_output and UNITTEST_VERDICT.search(text):
            unit_output = False
        quoted = unit_output and (text[:1].isspace() or bool(UNITTEST_PENDING.match(text)))
        if BUN_PANIC.match(text):
            crashed = True
        if match := XCTEST_RESTART.search(text):
            groups = [g for g in match.groups() if g]
            named.append(".".join(groups[:2]))
            crashed = True
        exited = PROCESS_EXIT.match(text)
        signal_exit = int(exited.group(1)) - 128 if exited else 0
        if 1 <= signal_exit <= 64:
            crashed = True
            signals.append(str(signal_exit))
        killed = SHELL_SIGNAL.search(text) and not passing and not unit_passed
        runtime = HELPER_KILLED.search(text) or killed or (
            ((CRASH.search(text) and not ASSERTION_MESSAGE.match(text)) or (not quoted and (CRASH_AT_START.search(text) or SIGNALED.search(text))))
            and not TEST_LINE.search(text) and not HEADING.match(text)
            and not console and not WORKERD_UNCAUGHT.match(text))
        if runtime:
            crashed = True
            if number := signal_of(text):
                signals.append(number)
        if crashed and ("$s" in text or re.match(r"^\s*\d+\s+\S+\s+0x[0-9a-f]+ ", text)):
            stack.append(text)
    for text in lines:
        if SWIFT_TEST_SUMMARY_FIXTURE.search(text):
            continue
        if RAN.search(text) or UNITTEST_LINE.match(text) or BUN_STARTED.match(text) or BUN_RESULT.match(text):
            result.ran = True
        if (match := BUN_RESULT.match(text)) and match.group(1) == "TIMEOUT":
            result.truncated.append(f"{match.group(2)} timed out (killed at the wrapper's hard limit)")
        if TRUNCATED.search(text) or NO_RESULT.search(text):
            why = re.sub(r"^##\[error\]|^::error[^:]*::", "", text).strip()
            result.truncated.append(why[:200])
    real = [text for text in lines if not SWIFT_TEST_SUMMARY_FIXTURE.search(text)]
    if names := failed_names(real):
        result.failed |= names
        result.ran = True
    result.sites = issue_sites(real)
    result.units = offender_units(real)
    unfinished = started - {m.group(1) for text in lines for m in [FINISHED.search(text)] if m}
    # Each cut-into pass closes one start, the longest name it fits (fooBar(), not foo() too); a run's own
    # summary ("✔ Test run with 1 test ...") is never one, so it does not close a test named run().
    for text in lines:
        if unfinished and "✔ Test " in text and not FINISHED.search(text) and not RUN_ENDED.search(text):
            if fits := [name for name in unfinished if spliced_pass(name, text)]:
                unfinished.discard(max(fits, key=len))
    unfinished |= ({m.group(1) for text in lines for m in [XC_STARTED.search(text)] if m}
                   - {m.group(1) for text in lines for m in [XC_FINISHED.search(text)] if m})
    if unfinished:
        result.truncated.append(f"{len(unfinished)} test(s) started and never finished: "
                                + "; ".join(sorted(unfinished)[:5]))
    runs = sum(1 for text in lines if RUN_STARTED.search(text))
    if runs > sum(1 for text in lines if RUN_ENDED.search(text)):
        result.truncated.append(f"{runs - sum(1 for text in lines if RUN_ENDED.search(text))} Swift Testing run(s) "
                                "started and printed no `Test run with` summary")
    finished = [m.group(1) for text in lines for m in [FINISHED.search(text)] if m]
    counted = sum(int(m.group(1)) for text in lines for m in [RUN_COUNT.search(text)] if m)
    if runs and counted < len(finished):
        # A summary counts every test of its run (skipped ones too), so it is never below the tests that ended.
        result.truncated.append(f"the summaries count {counted} tests but {len(finished)} finished")
    xc_suites = (sum(1 for text in lines if XC_SUITE_STARTED.search(text))
                 - sum(1 for text in lines if XC_SUITE_ENDED.search(text)))
    if xc_suites > 0:
        result.truncated.append(f"{xc_suites} XCTest suite(s) started and never finished")
    suites = ({m.group(1) for text in lines for m in [SUITE_STARTED.search(text)] if m}
              - {m.group(1) for text in lines for m in [SUITE_ENDED.search(text)] if m})
    if suites:
        result.truncated.append(f"{len(suites)} suite(s) started and never finished: " + "; ".join(sorted(suites)[:5]))
    last_end = max((n for n, text in enumerate(lines) if re.match(r"^=+ .*\bin [\d.]+s\b.*=+$", text)), default=-1)
    if any(re.match(r"^=+ test session starts =+$", text) for text in lines[last_end + 1:]):
        result.truncated.append("a pytest session printed no closing summary")
    # Per invocation: unittest activity after the last `Ran N tests` line is a run that never ended.
    # A run inside a step fail-fast stopped is the blocking step's red, not a cut-short run (fail_fast_stopped).
    last_ran = max((n for n, text in enumerate(lines) if re.match(r"^Ran \d+ tests? in ", text)), default=-1)
    stopped = fail_fast_stopped(lines)
    if any(UNITTEST_LINE.match(text) for n, text in enumerate(lines[last_ran + 1:], last_ran + 1) if n not in stopped):
        result.truncated.append("a unittest run printed no `Ran N tests` line")
    running = sum(1 for text in lines if CARGO_RUNNING.match(text))
    if running > sum(1 for text in lines if text.startswith("test result: ")):
        result.truncated.append("a cargo test binary printed no `test result:` line")
    if bun:
        read_bun(lines, result, [section for passing, section in sections if not passing])
    # A failure no parser names (unnamed_failures), read here, in the reading every consumer goes through (classify,
    # classify_any, judge()'s read_head, next_batch's expand_job), never per consumer (#41222's review F1).
    result.unnamed = runner_unnamed(real) + result.unnamed
    if result.unnamed:
        result.truncated.append(unnamed_why(result.unnamed))
    if crashed:
        who = named or crashed_tests(stack, started) or ["the test process"]
        signal = f"signal {signals[0]}" if signals else "no signal named"
        result.crashes = [f"{name} crashed ({signal})" for name in dict.fromkeys(who)]
    return result


# A job the runner went away under (2026-11-03: cmux#33162's `web / react-apps-base-check (3)`, job 126154996598, on a
# Blacksmith runner): GitHub fails it about 10 minutes later with this failure annotation, keeps no log (its logs
# endpoint answers BlobNotFound) and leaves the step it was in "in_progress". Its red is the infrastructure's, not a
# verdict about the change: like a cancelled job it has nothing to compare, is never the PR's own red, and needs a
# re-run (ci-failure-attribution.yml re-runs it once; cmuxterm-hq's next-autoland rerun_infra once a head).
LOST_RUNNER = re.compile(r"lost communication with the server|The runner has received a shutdown signal|"
                         r"The hosted runner encountered an error")
# The owned runner hook's own refusals while a job starts (hq#53221 at 8c147aef, 2026-12-10: seven non-required checks
# red on `Initialize containers`: "the controller refused the job's lease: controller answered 503 ... try again", and
# "no machine took the job within N s"). No step of the PR's ran: infra, a re-run, never its red.
RUNNER_HOOK_START = re.compile(
    r"cmux runner-hook: the controller refused the job's lease: controller answered 50[0-4]\b|"
    r"cmux runner-hook: no machine took the job within \d+ s")
RUNNER_HOOK_STEPS = re.compile(r"^(?:set up job|initialize containers)$", re.I)
BLOB_NOT_FOUND = re.compile(r"\bBlobNotFound\b|The specified blob does not exist")

# The same shutdown, seen from the log instead of an annotation. GitHub sends the job's process group SIGTERM and
# then prints this line, so the step it was in fails with exit 143 (128 + 15) and the job keeps a failed step: the
# `job with a failed step keeps its verdict` rule below then read the shutdown as the change's own crash. 2026-11-22,
# cmux#49751's `build / build x86_64-unknown-linux-musl` (run 44986426867, job 137098396057): "Process completed with
# exit code 143." directly above "The runner has received a shutdown signal.", on a tree whose diff is two
# cmux-tui/crates/acpmux files, read as "the test process crashed (signal 15)" in a job that runs no tests at all.
# Three pull requests sat on that reading at once (cmux#49751, cmux#49030 at exit 137, cmuxterm-hq#17509).
RUNNER_SHUTDOWN = re.compile(r"The runner has received a shutdown signal")
# 128 + a signal no process raises on itself: SIGHUP 1, SIGINT 2, SIGQUIT 3, SIGKILL 9, SIGTERM 15. Someone sent it
# (the runner shutting down, a cancel, a preemption, the kernel's OOM killer); a fault raises SIGSEGV, SIGABRT,
# SIGBUS, SIGILL, SIGFPE or SIGTRAP instead, and those keep their verdict wherever they appear.
SENT_SIGNAL_EXITS = {129: 1, 130: 2, 131: 3, 137: 9, 143: 15}


# The container hook that runs a job's steps on a leased machine also fails the job itself when it loses the machine
# after the job started: the runner sent no session state, the worker went silent mid-step, the step channel could not
# be opened or was lost, or the lease-holding step ended. Each is printed as the hook's own `##[error]` line, never a
# test's, and the step it cut short has no verdict, so the red is the infrastructure's and the job gets a re-run, even
# when that step reads as failed. A refused lease or no machine in time is RUNNER_HOOK_START's (only on the hook's own
# start steps). 2026-12-10: pull requests were stopped as their own red on such lines because their logs did not map
# onto steps (cmux#78970).
RUNNER_HOOK_INFRA = re.compile(
    r"^##\[error\]cmux runner-hook: (?:the runner sent no session state|worker lost: |"
    r"cannot open a step channel on the controller|the step channel was lost while waiting for a machine|"
    r"the lease-holding step \S+ ended)")


def runner_hook_infra(log: str) -> str | None:
    """Why LOG says the runner hook lost the job's machine mid-job (RUNNER_HOOK_INFRA), or None. Only the hook's own
    `##[error]` line counts, anchored at the line's start (log_lines), so a test quoting the words cannot match."""
    for text in log_lines(log):
        if RUNNER_HOOK_INFRA.match(text):
            return "its runner hook lost the machine for it: " + text[len("##[error]"):][:200]
    return None


def runner_shut_down(log: str) -> str | None:
    """Why LOG says the runner was shut down under this job, rather than the job failing, or None.

    Both halves are required: the runner's own shutdown notice, and a step that ended on a signal nobody raises on
    itself. A test quoting either phrase cannot produce the other -- PROCESS_EXIT matches only the runner's own
    `##[error]`/`::error` exit annotation, never a test's line."""
    # log_lines, like every other reader here: the job-logs endpoint prefixes each line with its job, step and
    # timestamp, and PROCESS_EXIT is anchored at the line's start.
    lines = log_lines(log)
    if not any(RUNNER_SHUTDOWN.search(text) for text in lines):
        return None
    for text in lines:
        if (match := PROCESS_EXIT.match(text)) and (number := SENT_SIGNAL_EXITS.get(int(match.group(1)))):
            return (f"the runner was shut down under it and its step ended with exit {match.group(1)} "
                    f"(128 + signal {number}, which nothing raises on itself): the job was cut short")
    return None


# A checkout step's red that is the network's or the reused workspace's, never the commit's: a partial clone's blob
# fetch that stalled (cmux jobs 139514965769, 139502980388, 139501266914, 2026-11-25: "could not fetch <sha> from
# promisor remote" after curl 28 "Operation too slow"), a fetch GitHub dropped, or a workspace an earlier job left
# behind. hq handbook sparse-checkout-left-on-a-reused-runner.md rule 8.
CHECKOUT_INFRA = re.compile(
    r"from promisor remote|Operation too slow|Failed to connect to|Could not resolve host|unable to access '|"
    r"RPC failed|early EOF|bad pack header|unexpected disconnect|transfer closed with|the remote end hung up|"
    r"The requested URL returned error: (?:5\d\d|429)|Connection (?:reset|refused|timed out)|"
    r"not uptodate\. Cannot merge|not uptodate; will not remove|fatal: not a git repository|index\.lock': File exists|"
    r"Another git process seems to be running")
# What the commit or its workflow did: a ref, path or option that is wrong is the PR's own red.
CHECKOUT_OWN = re.compile(
    r"not our ref|unadvertised object|couldn't find remote ref|invalid path|pathspec '[^'\n]{0,400}' did not match|"
    r"Repository not found|could not read Username|Permission to \S{1,200} denied|Input required|"
    r"Unexpected input|is not a valid|does not exist|Invalid (?:format|repository)")
CHECKOUT_STEP = re.compile(r"\bcheck[- ]?out\b|actions/checkout", re.I)


def checkout_infra(job, log):
    """Why failed JOB's red is infra (a re-run, no verdict), or None: every failed step is a checkout
    (actions/checkout), the section of LOG that failed is that action's own (its `##[group]Run actions/checkout`
    is the last step header before the first `##[error]`), and its lines show a network or workspace failure
    (CHECKOUT_INFRA) and nothing the commit or workflow caused (CHECKOUT_OWN). A checkout that went on and a later
    step that failed keeps its verdict, as does a log with no actions/checkout section."""
    if (job or {}).get("conclusion") != "failure" or not isinstance(log, str):
        return None
    steps = [step for step in (job or {}).get("steps") or [] if isinstance(step, dict)]
    failed = [str(step.get("name") or "") for step in steps if step.get("conclusion") == "failure"]  # step-name: classify
    if failed and not all(CHECKOUT_STEP.search(name) for name in failed):
        return None
    header, section, erred = None, [], False
    for text in log_lines(log):
        if text.startswith("##[group]Run "):
            if erred:
                break
            header, section = text[len("##[group]Run "):], []
            continue
        section.append(text)
        erred = erred or text.startswith("##[error]")
    if not erred or header is None or not header.startswith("actions/checkout"):
        return None
    if any(CHECKOUT_OWN.search(text) for text in section):
        return None
    hits = [text for text in section if CHECKOUT_INFRA.search(text)]
    if not hits:
        return None
    said = " ".join(hits[-1].removeprefix("##[error]").split())[:200]
    return f"its checkout step ({header.split()[0]}) failed on the network or a reused workspace: {said}"


# A job that died inside actions/checkout, before any step of the change ran: cmux#51655 at fd3c0b17 (2026-11-25),
# 'cmux-tui spec inventory / changes' (job 139448781664) failed in `Run actions/checkout@...` on "fatal: unable to
# access 'https://github.com/manaflow-ai/cmux/': Operation too slow" and "could not fetch ... from promisor remote",
# then "The process '/usr/local/bin/git' failed with exit code 128", and land-judge stopped the land own_red on it as
# "'changes' is not red on feat-cmux-next". The same reading as leo-workspace tools/ws-check failed_in_checkout
# (leo-workspace#11281): the step is the last "##[group]Run ..." line before the log's first ##[error], in the raw log
# and in `gh run view --log` alike. A step the job ran after that error (a checkout with continue-on-error, then the
# change's own steps) keeps its verdict. Whether the change itself can break the checkout (a submodule pin it moves)
# is the caller's to read: this reads the log only. The runner's own job-completed hook (`Run '/opt/cmux-job-clean.sh'`
# on the fleet, after "A job completed hook has been configured ...") is no step of the job: the read ends there.
CHECKOUT_RUN = "##[group]Run "
CHECKOUT_ACTION = "actions/checkout@"
JOB_COMPLETED_HOOK = "A job completed hook has been configured"


def died_in_checkout(log):
    """The first ##[error] line of LOG when it falls inside an actions/checkout step and no other step ran after it,
    else None."""
    step = None
    first = None
    for line in (log or "").splitlines():
        if JOB_COMPLETED_HOOK in line:
            break
        if CHECKOUT_RUN in line:
            step = line.split(CHECKOUT_RUN, 1)[1].strip()
            if first is not None and not step.startswith(CHECKOUT_ACTION):
                return None  # a step of the job's own ran after the checkout's error
        elif first is None and "##[error]" in line:
            if not (step and step.startswith(CHECKOUT_ACTION)):
                return None
            first = line.split("##[error]", 1)[1].strip()
    return first


# A job whose runner's own worker process (GitHub.Runner.Worker) crashed under it: 2026-11-25, cmux#50809's
# `web / react-apps-base-check` (run 45639356121, job 139341128013, runner cmux-runner-pool-c1c-0124) and cmux#50827's
# (run 45649635922, job 139340766008, cmux-runner-pool-w1b-0056). Each runner's disk filled, its worker could not write
# its own trace (`System.IO.IOException: No space left on device : '/home/runner/actions-runner/_diag/Worker_...log'`)
# and died on `Unhandled exception.` in GitHub.Runner.Worker.Program.Main, mid-step with no step failed and no log
# stored, leaving that stack as the job's one failure annotation. land-judge read it as "its per-test webview verdict
# names its own reds (react-apps-base-check failed: a red the replay names is the PR's own)" though no test ran. The
# annotation is the runner's, never a test's: its stack frames name the runner's own assembly, and the full disk is the
# runner's _diag directory. A job with a failed step keeps its verdict (a test that failed before the crash).
RUNNER_WORKER_CRASH = re.compile(r"^Unhandled exception\. .*(?:\n.*)*?\n\s+at GitHub\.Runner\.Worker\.", re.M)
RUNNER_DIAG_FULL = re.compile(r"No space left on device : '[^'\n]*/actions-runner/_diag/[^'\n]*'")


def runner_worker_crashed(job, annotations=()):
    """Why failed JOB's check-run ANNOTATIONS (dicts with "message" and "annotation_level", or plain messages) say its
    runner's worker crashed under it (RUNNER_WORKER_CRASH, or RUNNER_DIAG_FULL: the runner's own disk full), when no
    step of JOB failed; else None."""
    if (job or {}).get("conclusion") != "failure":
        return None
    if any(isinstance(step, dict) and step.get("conclusion") == "failure" for step in (job or {}).get("steps") or []):
        return None
    for note in annotations or ():
        if isinstance(note, dict):
            if (note.get("annotation_level") or "failure") != "failure":
                continue
            message = str(note.get("message") or "")
        else:
            message = str(note)
        full = RUNNER_DIAG_FULL.search(message)
        crash = RUNNER_WORKER_CRASH.search(message)
        if full or crash:
            said = (full or crash).group(0).splitlines()[0].strip()
            return f"its runner's worker crashed ({said[:200]}) before any step of it failed"
    return None


def lost_runner(job, annotations=(), log=None):
    """Why failed JOB (an Actions job or check run) is infra and no verdict, or None. ANNOTATIONS are its check run's
    annotations (dicts with "message" and "annotation_level", or plain messages); LOG, when the caller read it, is
    its log text or the error its read gave. Any one is enough: a failure annotation that says the runner was lost,
    or that its worker crashed with no step failed (runner_worker_crashed);
    a job that completed with a step still unfinished and no step failed (the runner stopped reporting mid-step); or
    a log GitHub never stored (BlobNotFound) with no step failed. A job with a failed step keeps its verdict, except
    the one case where the failed step is the shutdown itself (runner_shut_down): the runner's notice in LOG plus a
    step that ended on a sent signal, and a checkout step that failed on the network or a reused workspace
    (checkout_infra)."""
    if (job or {}).get("conclusion") != "failure":
        return None
    for note in annotations or ():
        if isinstance(note, dict):
            if (note.get("annotation_level") or "failure") != "failure":
                continue
            message = str(note.get("message") or "")
        else:
            message = str(note)
        if LOST_RUNNER.search(message):
            return "its runner was lost: " + " ".join(message.split())[:200]
    if why := runner_worker_crashed(job, annotations):
        return why
    if isinstance(log, str) and (why := runner_shut_down(log)):
        return why
    if why := checkout_infra(job, log):
        return why
    if isinstance(log, str) and (hit := RUNNER_HOOK_START.search(log)):
        failed = [str(step.get("name") or "") for step in (job or {}).get("steps") or []  # step-name: classify
                  if isinstance(step, dict) and step.get("conclusion") == "failure"]
        if failed and all(RUNNER_HOOK_STEPS.match(name.strip()) for name in failed):
            return f"the runner hook could not start it: {hit.group(0)[:200]!r}"
    if isinstance(log, str) and (why := runner_hook_infra(log)):
        return why
    steps = [step for step in (job or {}).get("steps") or [] if isinstance(step, dict)]
    if any(step.get("conclusion") == "failure" for step in steps):
        return None
    unfinished = [step for step in steps if step.get("status") != "completed"
                  and (step.get("status") == "in_progress" or step.get("started_at"))]
    if unfinished:
        said = unfinished[0].get("name")  # step-name: display
        return (f"it completed with step {said!r} still {unfinished[0].get('status')} and no "
                "step failed: its runner stopped reporting mid-step")
    if isinstance(log, str) and BLOB_NOT_FOUND.search(log):
        return "GitHub stored no log for it (BlobNotFound) and no step failed: its runner went away"
    return None


def is_test_red(found: Result, job: str = "") -> bool:
    """Whether this classifier owns the job's red: its log shows tests running, or the job is a test job by name.
    A compile or lint job that prints `Fatal error:` keeps the caller's own comparison."""
    return found.ran or bool(re.search(r"\btests?\b", job, re.I))


TAP_GROUP = "TAP final named results"
TAP_MARKER = "tap-test/v1 "


def exported_observations(lines: list[str]) -> list[dict] | None:
    """The runner's last whole export group wins over displayed excerpts. Conflicting duplicate ids are discarded."""
    complete = None
    pending, conflicts, inside = {}, set(), False
    for line in lines:
        if line in {"##[group]" + TAP_GROUP, "::group::" + TAP_GROUP}:
            pending, conflicts, inside = {}, set(), True
        elif inside and line in {"##[endgroup]", "::endgroup::"}:
            complete = [pending[name] for name in sorted(pending) if name not in conflicts]
            inside = False
        elif inside and line.startswith(TAP_MARKER):
            try:
                row = json.loads(line[len(TAP_MARKER):])
            except ValueError:
                continue
            if (not isinstance(row, dict) or row.get("schema") != "tap-test/v1"
                    or not all(isinstance(row.get(key), str) for key in ("file", "test", "outcome", "signature"))
                    or not row["file"] or not row["test"].startswith(row["file"] + " > ")
                    or row["outcome"] not in {"pass", "fail"}):
                continue
            observed = {key: row[key] for key in ("test", "outcome", "signature")}
            if row["test"] in pending and pending[row["test"]] != observed:
                conflicts.add(row["test"])
            pending[row["test"]] = observed
    return [] if inside else complete


def observations(log: str | None) -> list[dict]:
    """Positive named results from a whole run; absence, skips and infrastructure losses are never passes.

    Signatures use the classifier's Bun diagnostics, Swift issue lines, pytest's failure summary or cargo's panic
    sites (cargo_signatures). Other readers can still contribute a score, but an empty diagnostic cannot excuse a
    future failure of that test. Read once per text, like read().
    """
    if not log:
        return _observations(log)
    return _kept("observations", log, None, lambda: _observations(log))


def _observations(log: str | None) -> list[dict]:
    lines = lines_of(log or "")
    exported = exported_observations(lines)
    if exported is not None:
        return exported
    found = read(log)
    if found.crashes or found.truncated or any(LOST_RUNNER.search(line) or BLOB_NOT_FOUND.search(line) for line in lines):
        return []
    passed = set(found.passed)
    patterns = (
        re.compile(r"^✔ Test (.+?\))(?: with \d+ test cases?)? passed\b"),
        re.compile(r"^Test Case '-\[(\S+ \S+)\]' passed\b"),
        re.compile(r"^test (\S+) \.\.\. ok$"),
        re.compile(r"^(\S+ \([^)]+\)) \.\.\. ok$"),
        re.compile(r"^(\S+::\S+) PASSED(?: |$)"),
    )
    signatures: dict[str, list[str]] = {}
    for line in lines:
        if SWIFT_TEST_SUMMARY_FIXTURE.search(line):
            continue
        for pattern in patterns:
            if match := pattern.search(line):
                passed.add(match.group(1))
        # Final Swift failure lines include durations; only issue lines are a stable diagnostic. Pytest's short
        # summary includes the error. A bare FAILED marker from cargo/unittest is not an error signature; cargo's
        # panic sites are (cargo_signatures, below).
        for pattern in (FAILED[0], FAILED[4]):
            if (match := pattern.search(line)) and ("recorded an issue" in line or line.startswith("FAILED ")):
                signatures.setdefault(match.group(1), []).append(line)
    for name, sites in cargo_signatures(lines).items():
        signatures.setdefault(name, []).extend(sites)
    suites = {m.group(1).strip('"') for line in lines for m in [SUITE_FAILED.search(line)] if m}
    failures = {name for name in found.failed if name not in suites and not is_rule_failure(name)}
    return [{"test": name, "outcome": "fail" if name in failures else "pass",
             "signature": (found.messages.get(name) or "\n".join(sorted(set(signatures.get(name, [])))))
             if name in failures else ""} for name in sorted(passed | failures)]



def cargo_signatures(lines: list[str]) -> dict[str, list[str]]:
    """Each failed cargo test's diagnostic: `panicked at FILE:LINE:COL` for every panic its captured output holds
    (CARGO_OUTPUT, CARGO_PANIC), by test name. The site, never the message: a Rust panic message is formatted at run
    time (cmux-next-ios/rust's wireguard_bitrate_adapts_to_a_capped_link prints its ten measured bitrates, different
    every run; run 43865211609's attempts), so an exact message would never match the same assertion failing again,
    while the site names the assertion as Swift's issue line does. The thread's name and id are dropped for the same
    reason. A test whose output names no panic (a process exit, a harness timeout) has none, so no quarantine can
    excuse it. Each test's sites are an ordered set (a dict): a test's output is the PR's, and a list's membership test
    over a test that prints a panic site per line was quadratic in its log (PrLogReadersScale)."""
    found: dict[str, dict[str, None]] = {}
    name = None
    for text in lines:
        if match := CARGO_OUTPUT.match(text):
            name = match.group(1)
        elif text == "failures:" or text.startswith("test result: "):
            name = None
        elif name is not None and (match := CARGO_PANIC.match(text)):
            found.setdefault(name, {})[f"panicked at {match.group(1)}"] = None
    return {name: list(sites) for name, sites in found.items()}

TAP_STATE_URL = "https://raw.githubusercontent.com/manaflow-ai/cmux/ci-test-health/tap-tests.json"
TAP_MIN_OBSERVATIONS = 8
TAP_MIN_FLIP_RATE = 0.2
# The producer's bar for a timing flake: a row under TAP_MIN_FLIP_RATE that it quarantined anyway because its fails
# differ only in their numbers or stand apart (hq tools/fleet-reconcilers/tap_flakes.py TIMING_MIN_RATE, hq#14483).
TAP_TIMING_MIN_FLIP_RATE = 0.06
TAP_MAX_AGE = timedelta(hours=48)
# A test that failed, then passed on a rerun of the same commit, on this many commits within the producer's 7-day window
# is quarantined on that rerun evidence even before it has TAP_MIN_OBSERVATIONS base samples (most reruns are on PR
# heads, which the base ledger never sees). The producer caps the count it publishes at TAP_MAX_RERUN_FLIPS.
TAP_MIN_RERUN_FLIPS = 2
TAP_MAX_RERUN_FLIPS = 32
# Keep the consumer bound to the producer's public snapshot limits. A bounded
# list prevents malformed state from turning into an unbounded comparison,
# while the byte cap keeps one diagnostic cheap to inspect.
TAP_MAX_QUARANTINE_SIGNATURES = 32
TAP_MAX_SIGNATURE_BYTES = 4096


def load_flake_state(path: str | Path | None = None, *, fetch: bool = False) -> dict:
    """Read one public reconciler snapshot per invocation. TAP_TESTS_STATE=off disables the supplement.

    Callers that already have HQ's state pass it to classify directly. CLI callers fetch the public mirror once,
    with a bounded deadline and no credentials; unavailable/invalid state keeps the deterministic comparison.
    """
    selected = str(path) if path is not None else os.environ.get("TAP_TESTS_STATE", "")
    if selected.lower() in {"off", "0", "false"}:
        return {}
    try:
        if selected:
            state = json.loads(Path(selected).read_text())
        elif fetch:
            opener = urlopen if urlopen is not _STDLIB_URLOPEN else urllib.request.urlopen
            if opener is not _STDLIB_URLOPEN:
                with opener(TAP_STATE_URL, timeout=5) as response:
                    state = json.load(response)
            else:
                try:
                    pool = _http_pool()
                except ImportError:
                    with opener(TAP_STATE_URL, timeout=5) as response:
                        state = json.load(response)
                else:
                    _, raw, _ = pool.request(TAP_STATE_URL, 5, follow_redirects=True, raise_errors=True)
                    state = json.loads(raw)
        else:
            return {}
    except (OSError, ValueError, TypeError, URLError):
        return {}
    return state if isinstance(state, dict) and state.get("schema") == "tap-tests/v1" else {}


def canonical_job(job: str) -> str:
    """A matrix shard shares its test history with the other shards, never with another workflow."""
    return re.sub(r" \(\d+(?:/\d+)?\)$", "", job.rsplit(" / ", 1)[-1])


def _tap_time(value) -> datetime | None:
    try:
        when = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return when.astimezone(timezone.utc) if when.tzinfo else None
    except (AttributeError, TypeError, ValueError):
        return None


def _numberless(signature: str) -> str:
    """A diagnostic with its numbers taken out: what stays the same when only a measured value moves."""
    return re.sub(r"\d+(?:\.\d+)?", "#", signature)


def _tap_signature_matches(signature: str, quarantined: list[str]) -> bool:
    """The exact quarantined diagnostic, or a timing flake's: two or more quarantined signatures that differ only in
    their numbers also cover the same assertion missed by another amount, never other words."""
    if signature in quarantined:
        return True
    forms = {_numberless(value) for value in quarantined}
    return len(quarantined) >= 2 and len(forms) == 1 and _numberless(signature) in forms


def _tap_quarantine_signatures(value) -> list[str] | None:
    """Validate the producer-owned diagnostic binding for a quarantine row."""
    if not isinstance(value, list) or not value or len(value) > TAP_MAX_QUARANTINE_SIGNATURES:
        return None
    for signature in value:
        if not isinstance(signature, str) or not signature:
            return None
        try:
            if len(signature.encode("utf-8")) > TAP_MAX_SIGNATURE_BYTES:
                return None
        except UnicodeEncodeError:
            return None
    return value


def flaky_failures(head_log: str | None, job: str, workflow: str, state: dict | None,
                   *, now: datetime | None = None) -> dict[str, str]:
    """Matching recent quarantined base flakes, with an issue and enough measured flips; never a blanket waiver."""
    if not isinstance(state, dict) or state.get("schema") != "tap-tests/v1" or not workflow or not job:
        return {}
    now = now or datetime.now(timezone.utc)
    generated = _tap_time(state.get("generated_at"))
    if generated is None or not timedelta(0) <= now - generated <= TAP_MAX_AGE:
        return {}
    tests = state.get("tests")
    if not isinstance(tests, list):
        return {}
    matching: dict[str, list[dict]] = {}
    for row in tests:
        if (isinstance(row, dict) and row.get("workflow") == workflow and row.get("job") == canonical_job(job)
                and isinstance(row.get("test"), str)):
            matching.setdefault(row["test"], []).append(row)
    known = {}
    for observed in observations(head_log):
        name, signature = observed["test"], observed["signature"]
        rows = matching.get(name, [])
        if observed["outcome"] != "fail" or not signature or len(rows) != 1:
            continue
        row = rows[0]
        observed_at = _tap_time(row.get("last_observed_at"))
        if observed_at is None or not timedelta(0) <= now - observed_at <= TAP_MAX_AGE:
            continue
        counts = [row.get(key) for key in ("observations", "passes", "failures", "flips")]
        if any(type(value) is not int or value < 0 for value in counts):
            continue
        count, passes, failures, flips = counts
        # Recompute instead of trusting a rounded, corrupt or hand-edited score in the JSON.
        base_flake = (count >= TAP_MIN_OBSERVATIONS and passes + failures == count and passes and failures >= 2
                      and 2 <= flips < count and flips / (count - 1) >= TAP_TIMING_MIN_FLIP_RATE)
        reruns = row.get("rerun_flips")
        rerun_flake = (type(reruns) is int and TAP_MIN_RERUN_FLIPS <= reruns <= TAP_MAX_RERUN_FLIPS
                       and passes + failures == count)
        if not base_flake and not rerun_flake:
            continue
        quarantine = row.get("quarantine")
        historical_signatures = row.get("failure_signatures")
        quarantine_signatures = _tap_quarantine_signatures(
            quarantine.get("signatures") if isinstance(quarantine, dict) else None)
        # Under TAP_MIN_FLIP_RATE only the producer's timing-flake rows carry a quarantine; the floor stays its own.
        if (not isinstance(historical_signatures, list) or not historical_signatures
                or not all(isinstance(value, str) and value for value in historical_signatures)
                or quarantine_signatures is None or not _tap_signature_matches(signature, quarantine_signatures)):
            continue
        if not isinstance(quarantine, dict):
            continue
        until, issue = _tap_time(quarantine.get("until")), quarantine.get("issue", "")
        if until is None or not now < until <= now + timedelta(days=7) or not isinstance(issue, str) or not re.fullmatch(
                r"https://github\.com/manaflow-ai/cmux/issues/[1-9]\d*", issue):
            continue
        evidence = (f"base flake {flips}/{count - 1} flips" if base_flake
                    else f"rerun flake on {reruns} commits (failed, then passed on a rerun)")
        known[name] = f"{evidence}, quarantine {issue} until {quarantine['until']}"
    return known


def classify(head_log: str | None, base_log: str | None, job: str = "", base: str = "the base",
             *, flake_state: dict | None = None, workflow: str = "") -> Verdict | None:
    """The head job's red judged per test against the base job's log; None when the head's log names no failing
    test, crash or cut-short run (a lint or compile red: the caller judges it as before)."""
    head = read(head_log)
    if head_log is None:
        return Verdict(True, [f"{job or 'the job'}: its log could not be read, so no test can be compared with {base}"])
    if not is_test_red(head, job):
        return None
    if not head.failed and not head.crashes and not head.truncated:
        # Its tests (if any) passed: the red is a lint, compile or other step the caller judges as before.
        return None
    reasons = list(head.crashes)
    if head.truncated:
        reasons.append(f"{job or 'the job'}: per-test results are not whole ({head.truncated[0]})")
    base_result = read(base_log) if base_log is not None else Result()
    seen = base_result.failed
    flaky = flaky_failures(head_log, job, workflow, flake_state) if not (head.crashes or head.truncated) else {}
    new = sorted(head.failed - seen - flaky.keys())
    # A failure whose log prints its error (bun's) fails the same way only with the same error on both sides: an
    # assertion on the base does not excuse a TypeError on the head. Names with no error printed compare by name.
    differ = [name for name in sorted(head.failed & seen)
              if (head.messages.get(name) or base_result.messages.get(name))
              and not same_error(head.messages.get(name), base_result.messages.get(name)) and name not in flaky]
    if base_log is None and head.failed - flaky.keys():
        reasons.append(f"no {base} log to compare {len(head.failed)} failing test(s) with")
    elif new:
        named = [f"{name} ({head.messages[name]})" if head.messages.get(name) else name for name in new]
        reasons.append(f"{len(new)} failing test(s) pass or do not run on {base}: {'; '.join(named)[:600]}")
    if differ:
        said = [f"{name} ({head.messages.get(name) or 'no error read'} here; "
                f"{base_result.messages.get(name) or 'no error read'} on {base})" for name in differ]
        reasons.append(f"{len(differ)} test(s) fail differently on {base}: {'; '.join(said)[:600]}")
    # A display name says nothing about its suite, so the same one in two suites is two tests: compare the files
    # their issues name, and call it the head's own when neither side's files are the other's. The same test
    # failing at another line, or at a second expectation, still overlaps; with no file on a side, the name alone
    # decides, as before (cmux#35902). A function name may also be red here in two suites and there in one: a file of tests
    # (`...Tests.swift`) that the base's reds of that name do not touch is one more red test, whatever else they share.
    def another_test(name: str) -> bool:
        here, there = head.sites.get(name), base_result.sites.get(name)
        if not here or not there:
            return False
        return not here & there or (not name.startswith('"') and any(f.endswith("Tests.swift") for f in here - there))

    elsewhere = [name for name in sorted(head.failed & seen) if another_test(name)
                 and name not in flaky and name not in differ]
    if elsewhere:
        said = [f"{name} (here in {', '.join(sorted(head.sites[name]))}; "
                f"on {base} in {', '.join(sorted(base_result.sites[name]))})" for name in elsewhere]
        reasons.append(f"{len(elsewhere)} test(s) fail in other files than on {base}, so the name is "
                       f"two tests, not one red: {'; '.join(said)[:600]}")
    # A test failing on both sides fails as the base's only when the offenders its message lists are among the base's
    # (offender_units). With no offender read on a side, the name decides as before, and stderr says so.
    alike = sorted(head.failed & seen - set(differ) - set(elsewhere) - flaky.keys())
    grown = {name: sorted(head.units[name] - base_result.units[name]) for name in alike
             if head.units.get(name) and base_result.units.get(name) and head.units[name] - base_result.units[name]}
    if grown:
        said = [f"{name}: {', '.join(units)}" for name, units in grown.items()]
        reasons.append(f"{len(grown)} test(s) fail here with offender(s) {base} does not list: {'; '.join(said)[:600]}")
    blind = [name for name in alike if (name in head.units or name in base_result.units)
             and not (head.units.get(name) and base_result.units.get(name))]
    if blind and (key := (job, tuple(blind))) not in _UNITS_UNAVAILABLE:
        _UNITS_UNAVAILABLE.add(key)
        print(f"unit-level compare unavailable for {job or 'the job'}: {len(blind)} test(s) name no offender on "
              f"{'both sides' if not any(head.units.get(n) or base_result.units.get(n) for n in blind) else 'one side'}"
              f", compared by name: {', '.join(blind)[:300]}", file=sys.stderr)
    shared = [name for name in alike if name not in grown]
    shared += [f"{name} ({why})" for name, why in sorted(flaky.items())]
    return Verdict(bool(reasons), reasons, shared, grown)


def tap_flaky_names(log_dir: Path, state: dict, *, workflow: str, job: str) -> list[str]:
    """Names safe for guards_new_reds.py --flaky, from retained final head attempts and exact base signatures."""
    if os.environ.get("TAP_CI_ENABLED", "1") == "0" or not state:
        return []
    spec = importlib.util.spec_from_file_location("tap_web_results", Path(__file__).with_name("webviews_test_results.py"))
    exporter = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(exporter)
    try:
        records = exporter.tap_observations(log_dir / "summary", log_dir=log_dir)
        log = "\n".join(["::group::" + TAP_GROUP,
                         *(TAP_MARKER + json.dumps(row, ensure_ascii=True) for row in records), "::endgroup::"])
    except OSError:
        return []
    return sorted(flaky_failures(log, job, workflow, state))



def classify_any(head_log: str | None, bases: list, job: str = "", *, flake_state: dict | None = None,
                 workflow: str = "") -> Verdict | None:
    """classify against several base logs (BASES: [(label, log)], newest first): a head failing test is the base's
    when it fails the same way on any one of them (base_red_excuse.py's window). A crash or a cut-short head run is
    the head's whatever the bases show, judged as classify judges it against the newest. shared names, for each test,
    the first base it failed on: `name (label)`."""
    verdicts = [(label, classify(head_log, log, job, label)) for label, log in bases] or [("", classify(head_log, None, job))]
    first = verdicts[0][1]
    head = read(head_log)
    if first is None or len(verdicts) == 1 or head_log is None or head.crashes or head.truncated:
        if first is not None and flake_state:
            label, text = bases[0] if bases else ("the base", None)
            return classify(head_log, text, job, label, flake_state=flake_state, workflow=workflow)
        return first
    on: dict = {}
    for label, verdict in verdicts:
        for name in verdict.shared:
            on.setdefault(name, label)
    for name, why in flaky_failures(head_log, job, workflow, flake_state).items():
        on.setdefault(name, why)
    new = sorted(head.failed - on.keys())
    labels = ", ".join(label for label, _ in verdicts)
    grown = first.units_new
    named = [f"{name} (offender(s) none of them lists: {', '.join(grown[name])})" if name in grown else name
             for name in new]
    reasons = [f"{len(new)} failing test(s) pass, do not run or fail differently on each of {labels}: "
               f"{'; '.join(named)[:600]}"] if new else []
    return Verdict(bool(new), reasons, [f"{name} ({on[name]})" for name in sorted(on)],
                   {name: grown[name] for name in new if name in grown})

# The webview tests (scripts/ci/run-webviews-tests.sh, bun), judged per test across jobs. One test file runs in
# a head shard (`react-apps-check (N)`) and, when red, is replayed on the merge parent by `react-apps-base-check (N)`,
# while the base's own push runs it in whichever shard it falls in; a per-job comparison never matches those names
# (2026-10-29: agent-pane-no-capsules, red on the base as `react-apps-check (1)`, charged to a PR as
# `react-apps-base-check (4)`). So a test is named by its file and its title (webviews_test_results.py's `FILE >
# TEST`, or `FILE` for a file that failed naming no test), and compared with its error (the bun `error:` line and the
# test file's line it failed at) against every base job that ran it.
WEB_FILE = r"(test/\S+?\.[cm]?[jt]sx?)"
WEB_GROUP = re.compile(r"^##\[group\](FAIL|TIMEOUT) " + WEB_FILE + r"\b")  # a red file's log, run-webviews-tests.sh
WEB_SUMMARY = re.compile(r"^(FAIL|TIMEOUT) " + WEB_FILE + r" \(limit")  # its line in the run's closing list
WEB_FAIL = re.compile(r"^\(fail\) (.+?)(?: \[[0-9.]+m?s\])?$")
WEB_ERROR = re.compile(r"^error: (.+)$")
WEB_AT = re.compile(r"\bat .*?/webviews/" + WEB_FILE + r":(\d+):\d+\)?$")
WEB_RETRY = "--- retry, alone ---"
# guards_new_reds.py --label "Webview test": the tests a base replay charged to the change (errors) or found red on
# the merge parent too (warnings), as GitHub prints the annotations.
WEB_CHARGED = re.compile(r"^##\[(error|warning)\]" + WEB_FILE + r"(?: > (.+))?$")
# guards_new_reds.py's `webview test red step (unknown): NAME`: a head red the base replay never reached (its first
# replay stopped at CMUX_WEB_TEST_STOP_AT, webviews_test_results.py --mark-unreached), deferred to the merge gate. Its
# annotation is a warning ("base result unavailable"), which WEB_CHARGED alone read as cleared on the merge parent:
# cmux#54692's replay (job 138764620789) had 593 such tests, 0 charged, and the merge gate compared only its head
# re-run's one file. An unknown test is compared with the base's runs here like a charged one, never cleared.
WEB_UNKNOWN = re.compile(r"^webview test red step \(unknown\): " + WEB_FILE + r"(?: > (.+))?$")
# A base replay's log is two runs (2026-11-08, ci-web.yml react-apps-base-check): first the merge parent's run of the
# head's red files, then, after this line, the files it charged re-run alone on the head, and guards_new_reds.py's
# verdict again with that re-run (a test that passed alone there is a warning now, no longer charged). Only the part
# after the line is the head's: a file that timed out on the merge parent (cmux#34111's replay (2), whose base run
# timed out transcript-toggle-round-trip-browser) is the base's, never a cut-short head run; and only its verdict is
# final. A replay with no such line (no head re-run) holds no run of the head at all.
WEB_HEAD_RERUN = "re-running alone on the head:"
# guards_new_reds.py's closing line of a compare: its charged-test verdict is whole only once this is printed. A
# replay whose last compare (after its head re-run, or its only one) printed none ended before it judged anything:
# its charged tests, or the head re-run's failures, are no verdict to compare with the base (review follow-up (1)
# on #38380), so the replay is the head's own.
# The whole line, anchored at both ends: a log cut off after "red on the base too" printed no verdict (review F1 on
# #38434). A runner copied from before guards_new_reds.py counted flakes prints no flaky count.
WEB_VERDICT = re.compile(r"^\d+ webview test steps red on this change, \d+ red on the base too, "
                         r"(?:\d+ flaky on the base, )?\d+ fixed$")
NO_WEB_VERDICT = "its replay printed no final charged-test verdict (guards_new_reds.py's closing line)"


def web_head_part(log: str | None) -> str:
    """The part of a webview test job's log that ran the head: all of a head shard's; of a base replay's (it prints
    guards_new_reds.py's WEB_CHARGED verdicts), only what follows its last WEB_HEAD_RERUN line, and nothing when it
    re-ran nothing on the head."""
    if not log:
        return ""
    raw = log.splitlines()
    texts = log_lines(log)
    if not any(WEB_CHARGED.match(text) for text in texts):
        return log
    rerun = max((n for n, text in enumerate(texts) if text == WEB_HEAD_RERUN), default=None)
    return "" if rerun is None else "\n".join(raw[rerun + 1:])


class WebFailures:
    """What one webview test job log says: failed ({`FILE > TEST` or `FILE`: error, "" when none was printed}),
    timed_out and crashed files, and charged/shared (a base replay's guards_new_reds verdicts, by name)."""

    def __init__(self):
        self.failed: dict = {}
        self.timed_out: set = set()
        self.crashed: set = set()
        self.charged: set = set()
        self.shared: set = set()
        self.unknown: set = set()  # WEB_UNKNOWN: no base result, compared with the base like a charged test
        self.truncated: list = []


def web_failures(log: str | None) -> WebFailures:
    """The webview tests a job log names as failed, with each one's diagnostic. A retry's alone attempt supplies
    its failing names and errors, matching webviews_test_results.py; runtime failures remain unconditionally own."""
    found = WebFailures()
    if not log:
        return found
    current = None  # the red file whose log this is
    error: list[str] = []
    where = ""
    in_stack = False
    summary = False
    grouped = False
    pending: dict[str, int] = {}

    def diagnostic():
        said = "\n".join(error)
        return f"{said} at {where}" if said and where else said

    def end_file():
        if current and error:
            said = diagnostic()
            if current in found.failed and found.failed[current] != said:
                said = "\n--- repeated failure ---\n".join(sorted({found.failed[current], said}))
            found.failed[current] = said

    texts = lines_of(log)
    if any(WEB_CHARGED.match(text) for text in texts):
        # A base replay: only its head re-run, and the verdict after it, are the head's (web_head_part).
        rerun = max((n for n, text in enumerate(texts) if text == WEB_HEAD_RERUN), default=None)
        if not any(WEB_VERDICT.match(text) for text in texts[(rerun or -1) + 1:]):
            found.truncated.append(NO_WEB_VERDICT)
        if rerun is None:
            for text in texts:
                if match := WEB_CHARGED.match(text):
                    (found.charged if match.group(1) == "error" else found.shared).add(
                        match.group(2) + (f" > {match.group(3)}" if match.group(3) else ""))
                elif match := WEB_UNKNOWN.match(text):
                    found.unknown.add(match.group(1) + (f" > {match.group(2)}" if match.group(2) else ""))
            found.shared -= found.unknown
            return found
        texts = lines_of(web_head_part(log))
    for text in texts:
        if match := BUN_STARTED.match(text):
            name = match.group(1)
            pending[name] = pending.get(name, 0) + 1
            summary = False
        elif (match := BUN_RESULT.match(text)) and not WEB_SUMMARY.match(text):
            name = match.group(2)
            if pending.get(name, 0):
                pending[name] -= 1
        if match := WEB_GROUP.match(text):
            end_file()
            current, error, where, in_stack = match.group(2), [], "", False
            grouped = True
            if match.group(1) == "TIMEOUT":
                found.timed_out.add(current)
            continue
        if text.startswith("### webviews tests:"):
            end_file()
            current = None
            summary = True
            continue
        if match := WEB_SUMMARY.match(text):
            name = match.group(2)
            if match.group(1) == "TIMEOUT":
                found.timed_out.add(name)
            elif not any(key == name or key.startswith(name + " > ") for key in found.failed):
                found.failed[name] = ""  # a red file that named no test (it did not load)
            continue
        if match := WEB_CHARGED.match(text):
            (found.charged if match.group(1) == "error" else found.shared).add(
                match.group(2) + (f" > {match.group(3)}" if match.group(3) else ""))
            continue
        if match := WEB_UNKNOWN.match(text):
            found.unknown.add(match.group(1) + (f" > {match.group(2)}" if match.group(2) else ""))
            continue
        if current is None:
            continue
        if "... output truncated;" in text:
            found.truncated.append(f"{current}: its diagnostic was truncated")
        if text == "##[endgroup]":
            end_file()
            current = None
        elif text == WEB_RETRY:
            # The base replay runs a file alone. Compare the final alone attempt, as
            # webviews_test_results.py does, without letting an earlier error overwrite it.
            found.failed = {key: value for key, value in found.failed.items()
                            if key != current and not key.startswith(current + " > ")}
            error, where, in_stack = [], "", False
        elif match := WEB_ERROR.match(text):
            error.append(match.group(1).strip())
            in_stack = False
        elif (match := WEB_AT.search(text)) and match.group(1) == current and not where:
            where = f"{match.group(1)}:{match.group(2)}"
            in_stack = True
        elif text.lstrip().startswith("at "):
            in_stack = True
        elif match := WEB_FAIL.match(text):
            key = f"{current} > {match.group(1)}"
            said = diagnostic()
            if key in found.failed and found.failed[key] != said:
                # Multiple diagnostics for one title must not silently overwrite a new red.
                said = "\n--- repeated failure ---\n".join(sorted({found.failed[key], said}))
            found.failed[key] = said
            error, where, in_stack = [], "", False
        elif text.startswith("(pass) "):
            end_file()  # an unhandled error is not the passing test's diagnostic
            error, where, in_stack = [], "", False
        elif error and not in_stack and text.strip():
            error.append(text.strip())
    end_file()
    if (grouped or pending) and not summary:
        found.truncated.append("its webview run printed no closing summary")
    unfinished = sorted(name for name, count in pending.items() if count)
    if unfinished:
        found.truncated.append("webview files started and never finished: " + "; ".join(unfinished))
    # Keep the common runtime and cut-short detection; Bun assertion titles can quote
    # crash words, so result lines are not runtime diagnostics.
    runtime = read("\n".join(text for text in texts if not WEB_FAIL.match(text)
                             and not text.startswith("(pass) ")), bun=False)
    found.crashed.update(runtime.crashes)
    found.truncated.extend(runtime.truncated)
    found.shared -= found.unknown  # its "base result unavailable" warning is no base verdict
    return found


def merged_web(logs: list) -> WebFailures:
    out = WebFailures()
    for log in logs:
        got = web_failures(log)
        for key, said in got.failed.items():
            if key in out.failed and out.failed[key] != said:
                said = "\n--- repeated failure ---\n".join(sorted({out.failed[key], said}))
            out.failed[key] = said
        out.timed_out |= got.timed_out
        out.crashed |= got.crashed
        out.charged |= got.charged
        out.shared |= got.shared
        out.unknown |= got.unknown
        out.truncated.extend(got.truncated)
    return out


def web_head(head_logs: list, job: str = "", base: str = "the base"):
    """The head side of a red webview test job, for classify_web and classify_web_window: (names, head failures,
    reasons that make it the head's own whatever the base shows), a Verdict when no base can matter (an unreadable
    head log), or None when the red job's log names no failing webview test."""
    if not head_logs or any(log is None for log in head_logs):
        return Verdict(True, [f"{job or 'the job'}: its log could not be read, so no test can be compared with {base}"])
    red = web_failures(head_logs[0])
    # The replay's verdict: what it charged, and what it had no base result for (WEB_UNKNOWN), both compared here.
    replayed = red.charged | red.unknown
    names = sorted(replayed) if replayed else sorted(red.failed)
    if not names and not red.timed_out and not red.crashed and not red.truncated:
        return None
    # A replay's own log holds the merge parent's runs of those files, never the head's: the head's errors come from
    # the head's other jobs then.
    head = merged_web([log for log in (head_logs[1:] if replayed else head_logs) if log is not None])
    if replayed:
        files = {name.split(" > ", 1)[0] for name in replayed}
        # Replay annotations need not name an unhandled error that the head emitted
        # outside a test. Every head diagnostic in the charged files must be compared.
        # A named test the final verdict cleared (a warning: red on the merge parent too, flaky there, or passed alone
        # on the head) is not the change's, though its file is charged for another test (review F2 on #38380).
        names = sorted(set(names) | {name for name in head.failed if name.split(" > ", 1)[0] in files
                                     and not (" > " in name and name in red.shared)})
    reasons = sorted(red.crashed | head.crashed)
    reasons += [f"{name} timed out (a cut-short run is never a base red)"
                for name in sorted(red.timed_out | head.timed_out)]
    reasons += sorted(set(red.truncated + head.truncated))
    return names, head, reasons


def web_compare(names: list, head: WebFailures, base_logs: list, base: str) -> tuple[list, list, list]:
    """(new, differ, shared): which of NAMES the base logs do not fail, fail with another error, or fail the same
    way as the head."""
    seen = merged_web(base_logs)
    new, differ, shared = [], [], []
    for name in names:
        if name not in seen.failed:
            new.append(name)
            continue
        mine, theirs = head.failed.get(name, ""), seen.failed[name]
        if not same_error(mine, theirs):
            differ.append(f"{name} ({mine or 'no error read'} here; {theirs or 'no error read'} on {base})")
            continue
        shared.append(name)
    return new, differ, shared


def classify_web(head_logs: list, base_logs: list, job: str = "", base: str = "the base") -> Verdict | None:
    """A red webview test job (a head shard, or the base replay that charged tests to the change) judged per test
    against every base job that ran those tests: own unless each test the head is red on fails on the base too with
    the same error. head_logs: the red job's log first, then the logs of the head's other jobs that ran the same
    files (where each failure's error is printed); base_logs: the base's red webview test jobs. None when the red job's
    log names no failing webview test (not a webview test red: the caller judges it as before). A file that timed out
    or crashed, an unreadable log, or a test whose error is printed on only one side is the head's own."""
    got = web_head(head_logs, job, base)
    if got is None or isinstance(got, Verdict):
        return got
    names, head, reasons = got
    if any(log is None for log in base_logs) or not base_logs:
        reasons.append(f"no readable {base} webview test log to compare {len(names)} failing test(s) with")
        return Verdict(True, reasons)
    new, differ, shared = web_compare(names, head, base_logs, base)
    if new:
        reasons.append(f"{len(new)} failing test(s) pass or do not run on {base}: {'; '.join(new)[:600]}")
    if differ:
        reasons.append(f"{len(differ)} test(s) fail differently on {base}: {'; '.join(differ)[:600]}")
    return Verdict(bool(reasons), reasons, shared)


def classify_web_window(head_logs: list, windows, job: str = "", base: str = "the base") -> Verdict | None:
    """classify_web against a window of base verdicts: WINDOWS yields (label, that base run's red webview test job
    logs), newest first, and is read only while a head test is still unmatched. A failing test is the base's when one
    base run of the window fails it with the same error; each run is compared alone, since two runs' different errors
    for one test joined (merged_web) match neither. Crashes, timeouts and cut-short head runs are the head's own before
    any base log is read. Shared names carry the label of the run that matched them."""
    got = web_head(head_logs, job, base)
    if got is None or isinstance(got, Verdict):
        return got
    names, head, reasons = got
    if reasons:
        return Verdict(True, reasons)
    left, shared, labels, newest = list(names), [], [], None
    for label, base_logs in windows:
        labels.append(label)
        if not base_logs or any(log is None for log in base_logs):
            return Verdict(True, [f"no readable {base} webview test log in {label} to compare "
                                  f"{len(left)} failing test(s) with"])
        new, differ, matched = web_compare(left, head, base_logs, label)
        if newest is None:  # the newest run's word on each test, named when none of the window matches it
            newest = dict(zip(new, new)) | dict(zip([name for name in left if name not in new and name not in matched],
                                                    differ))
        shared += [f"{name} ({label})" for name in matched]
        left = [name for name in left if name not in matched]
        if not left:
            return Verdict(False, [], shared)
    if not labels:
        return Verdict(True, [f"no {base} webview test verdict to compare {len(names)} failing test(s) with"])
    new = [name for name in left if newest.get(name) == name]
    differ = [newest[name] for name in left if newest.get(name) != name]
    if new:
        reasons.append(f"{len(new)} failing test(s) pass or do not run on {', '.join(labels)}: {'; '.join(new)[:600]}")
    if differ:
        reasons.append(f"{len(differ)} test(s) fail on none of {', '.join(labels)} the same way; on {labels[0]}: "
                       f"{'; '.join(differ)[:600]}")
    return Verdict(True, reasons, shared)


# A head shard GitHub cancelled or timed out mid-run (cmux#39676, 2026-11-09: `web / react-apps-check (1)` ran 31 min,
# its retries spent the time budget, and jobs 129249378930 and 129359593602 were cancelled) never printed its closing
# summary or a red file's `##[group]FAIL` log: run-webviews-tests.sh keeps each red file's raw log for that summary. Its
# live `START` / `PASS` / `FAIL` / `TIMEOUT` lines still name every file it judged. So a cancelled shard is judged per
# file (the internal-router coordinator, 2026-11-09: "a timed-out/cancelled shard whose failing files also fail the same way on base is
# classified as base red, not 'no verdict'"): the files whose last result is FAIL, and any file it started and never
# finished (the one running at the cancel), each red on a base webview run of the window. It is never excused when it
# names no such file (a shard cancelled while green has no failure to share), when a file timed out on its own or the
# run crashed (both the head's whatever the base shows), or when any one file is not red on the base. A file that
# failed and then passed its retry is a pass, as the runner counts it. The files the cancel kept from running are not
# judged at all: they are named in the audit line, and the merged head's own push runs them.
def web_cut_short(log: str | None) -> tuple[list[str], list[str], list[str]] | None:
    """(red files: each file whose last live result is FAIL, then each started and never finished; files that timed
    out alone; crashes) from a head shard's cut-short log, or None when the log is unreadable."""
    if log is None:
        return None
    last: dict[str, str] = {}
    pending: dict[str, int] = {}
    for text in lines_of(log):
        if WEB_SUMMARY.match(text):
            continue
        if match := BUN_STARTED.match(text):
            pending[match.group(1)] = pending.get(match.group(1), 0) + 1
        elif match := BUN_RESULT.match(text):
            name = match.group(2)
            last[name] = match.group(1)
            if pending.get(name, 0):
                pending[name] -= 1
    found = web_failures(log)
    red = sorted(name for name, result in last.items() if result == "FAIL")
    red += sorted(name for name, count in pending.items() if count and name not in red)
    timed_out = sorted({name for name, result in last.items() if result == "TIMEOUT"} | found.timed_out)
    return red, timed_out, sorted(found.crashed)


def web_base_red_files(base_logs: list) -> set[str]:
    """The webview test files the base logs name as red: failed (any of their tests, or the file). A file that only
    timed out on the base is not red there: a cut-short file is never a base red, on the head or on the base (review
    of #39840, F1)."""
    seen = merged_web(base_logs)
    return {name.split(" > ", 1)[0] for name in seen.failed}


def classify_web_cut_short(head_log: str | None, windows, job: str = "", base: str = "the base") -> Verdict | None:
    """A cancelled or timed-out head shard judged per file (the rule above) against WINDOWS, which yields (label, that
    base run's red webview test job logs) newest first, read only while a head file is unmatched: shared when every
    red file is red on some run of the window. None when the log names no red file (no failure to compare: the caller
    refuses it as no verdict). A crash, a file that timed out alone, or an unreadable log is the head's own."""
    got = web_cut_short(head_log)
    if got is None:
        return Verdict(True, [f"{job or 'the job'}: its log could not be read, so no file can be compared with {base}"])
    red, timed_out, crashed = got
    reasons = crashed + [f"{name} timed out (a cut-short file is never a base red)" for name in timed_out]
    if reasons:
        return Verdict(True, reasons)
    if not red:
        return None
    left, shared, labels = list(red), [], []
    for label, base_logs in windows:
        labels.append(label)
        if not base_logs or any(log is None for log in base_logs):
            return Verdict(True, [f"no readable {base} webview test log in {label} to compare {len(left)} red "
                                  "file(s) with"])
        on_base = web_base_red_files(base_logs)
        shared += [f"{name} ({label})" for name in left if name in on_base]
        left = [name for name in left if name not in on_base]
        if not left:
            return Verdict(False, [], shared)
    if not labels:
        return Verdict(True, [f"no {base} webview test verdict to compare {len(red)} red file(s) with"])
    return Verdict(True, [f"{len(left)} red file(s) pass or do not run on {', '.join(labels)}: "
                          f"{'; '.join(left)[:600]}"], shared)


# (Until 2026-11-21; the post-merge batch tier, cmux-next-post-merge.yml, now runs the base web checks and bisects
# its own reds, so no new `web bisect` lines come. bisect_report still reads the old runs.)
# A coalesced feat-cmux-next web run (cmux-next-web.yml runs its web checks at most once every 30 minutes, on the
# newest push, routed from the last run's commit) covers several commits. When its webview tests go red, its
# `web bisect` job (scripts/ci/web_coalesce.py bisect) re-runs only the new red files, only on those commits, and
# prints one line a file. bisect_report reads them, so a reader of push verdicts (HQ's base-red-watch) still names the
# first red commit and its pull request rather than the run's whole range:
#   web bisect: first red at SHA (#N|a direct push) after GREEN_SHA: FILE[ (TESTS)]
#   web bisect: red before the range at BASE_SHA: FILE       (red at the run before: not this range's)
#   web bisect: flaky on the base: FILE                      (flips by itself on the base, or no input changed)
#   web bisect: unresolved between LO_SHA and HI_SHA: FILE   (first red somewhere in (LO, HI])
BISECT_LINE = re.compile(
    r"web bisect: (?:first red at (?P<first>[0-9a-f]{40}) \((?:#(?P<pr>\d+)|a direct push)\) after (?P<green>[0-9a-f]{40})"
    r"|red before the range at (?P<base>[0-9a-f]{40})|(?P<flaky>flaky on the base)"
    r"|unresolved between (?P<lo>[0-9a-f]{40}) and (?P<hi>[0-9a-f]{40})): (?P<file>\S+?)(?: \(.*\))?$")


def bisect_report(log: str | None) -> dict[str, dict]:
    """{webview test file: {"kind": first|base|flaky|unresolved, "first_red", "green", "pr"}} from a `web bisect` job's
    log (its echoed script is never read). first: FIRST_RED is the file's first red commit, GREEN the commit before
    it, PR its pull request number or None for a direct push. unresolved: the first red is after GREEN, at or before
    FIRST_RED. base and flaky name no commit of the range."""
    found: dict[str, dict] = {}
    for text in lines_of(log or ""):
        match = BISECT_LINE.search(text)
        if not match:
            continue
        if match["first"]:
            got = {"kind": "first", "first_red": match["first"], "green": match["green"],
                   "pr": int(match["pr"]) if match["pr"] else None}
        elif match["base"]:
            got = {"kind": "base", "first_red": None, "green": None, "pr": None}
        elif match["flaky"]:
            got = {"kind": "flaky", "first_red": None, "green": None, "pr": None}
        else:
            got = {"kind": "unresolved", "first_red": match["hi"], "green": match["lo"], "pr": None}
        found.setdefault(match["file"], got)
    return found


# Gallery health's health.json: a shard's broken states and its states over their ready-time budget.
GALLERY_KEYS = ("fresh", "known", "slow")
# A render the browser lost: a crash, never a state the base can share.
GALLERY_CRASH = re.compile(r"\bcrash|Target (?:page, context or browser )?(?:has been )?closed|"
                           r"browser has (?:been )?(?:disconnected|closed)|\bsignal\b|\bSIG[A-Z]+\b", re.I)
GALLERY_SLOW = "over its ready-time budget"
# A state past its layout-shift baseline (shift-baseline.ts); older checkers wrote no `shifted` list.
GALLERY_SHIFT = "past its layout-shift baseline"
# A state with a layout move the layout-motion contract does not declare (undeclared-baseline.ts).
GALLERY_UNDECLARED = "makes an undeclared layout move"


def gallery_read(text: str | None, keep_known: bool = False) -> Result:
    """The red states a gallery health shard wrote (`state: kind`, numbers masked), its crashes and whether it is
    whole. `keep_known` counts the allowlist's states too: on the base they are broken the same way."""
    result = Result()
    if text is None or not text.strip():
        result.truncated.append("its health.json is missing (the render was cut short or never ran)"
                                if text is None else "its health.json is empty")
        return result
    try:
        found = json.loads(text)
    except ValueError as error:
        result.truncated.append(f"its health.json is not JSON ({error})")
        return result
    if not isinstance(found, dict):
        result.truncated.append("its health.json is not a verdict")
        return result
    if found.get("error"):
        result.truncated.append(str(found["error"])[:200])
        return result
    if not all(isinstance(found.get(key), list) for key in GALLERY_KEYS):
        result.truncated.append("its health.json has no verdict (" + ", ".join(GALLERY_KEYS) + ")")
        return result
    result.ran = True
    broken = found["fresh"] + (found["known"] if keep_known else [])
    for item in broken:
        state, reason = str(item.get("state", "")), str(item.get("reason", ""))
        if reason.startswith("did not render:") and GALLERY_CRASH.search(reason):
            result.crashes.append(f"{state} crashed ({reason[:200]})")
        result.failed.add(f"{state}: {re.sub(r'[0-9]+', '#', reason)}")
    for item in found["slow"]:
        result.failed.add(f"{item.get('state', '')}: {GALLERY_SLOW}")
    for item in found.get("shifted") or []:
        result.failed.add(f"{item.get('state', '')}: {GALLERY_SHIFT}")
    for item in found.get("undeclared") or []:
        result.failed.add(f"{item.get('state', '')}: {GALLERY_UNDECLARED}")
    for item in found.get("geometry") or []:
        for violation in item.get("violations") or []:
            result.failed.add(f"{item.get('state', '')}: breaks {violation.get('key', '')}")
    return result


def gallery_states(text: str | None) -> list[str]:
    """The head's red states (`entry#variant`): the only states the base replays, every case of each."""
    return sorted({name.split(": ", 1)[0] for name in gallery_read(text).failed})


def gallery_entries(text: str | None) -> list[str]:
    """The gallery entries (`entry` of `entry#variant`) of the head's red states: what the base's manifest names."""
    return sorted({state.rsplit("#", 1)[0] for state in gallery_states(text)})


def gallery_classify(head_text: str | None, base_text, base: str = "the base") -> Verdict | None:
    """A gallery health shard's red judged per state against the same states rendered on the base; None when the
    head's shard is whole and has nothing red. `base_text` may be several base renders: a state red the same way
    in any of them is the base's. The head keeps a state red only when every retry shows it, so a base render that
    had to show it every time too would call a state that flakes on the base the head's own."""
    head = gallery_read(head_text)
    if not head.failed and not head.crashes and not head.truncated:
        return None
    reasons = list(head.crashes)
    if head.truncated:
        reasons.append(f"gallery health: per-state results are not whole ({head.truncated[0]})")
    renders = base_text if isinstance(base_text, (list, tuple)) else [base_text]
    seen = Result()
    for text in renders or [None]:
        found = gallery_read(text, keep_known=True)
        seen.truncated.extend(found.truncated)
        seen.failed |= found.failed
    if seen.truncated:
        reasons.append(f"no whole base result on {base} to compare {len(head.failed)} red state(s) with "
                       f"({seen.truncated[0]})")
    elif new := sorted(head.failed - seen.failed):
        reasons.append(f"{len(new)} red state(s) render or are red another way on {base}: {'; '.join(new)[:600]}")
    return Verdict(bool(reasons), reasons, sorted(head.failed & seen.failed) if not seen.truncated else [])


def gallery_main(args) -> int:
    read_text = lambda path: path.read_text(errors="replace") if path and path.is_file() else None
    head = read_text(args.head)
    if args.entries or args.states:
        found = gallery_read(head)
        if found.crashes or found.truncated:
            print("own red: " + "; ".join(found.crashes + found.truncated[:1]), file=sys.stderr)
            return 1
        print(",".join(gallery_states(head) if args.states else gallery_entries(head)))
        return 0 if found.failed else 2
    verdict = gallery_classify(head, [read_text(path) for path in args.base or []] or None, args.base_name)
    if args.json:
        print(json.dumps(None if verdict is None else
                         {"own": verdict.own, "reasons": verdict.reasons, "shared": verdict.shared}))
    elif verdict is None:
        print("not a gallery red: the shard has no broken or over-budget state")
    else:
        if args.annotate:
            # Base reds are warnings (the rulebook); the head's own reds stay failures.
            for name in verdict.shared:
                print(f"::warning title=gallery health: base red::{name} (red the same way on {args.base_name})")
            for reason in verdict.reasons:
                print(f"::error title=gallery health::{reason}")
        if verdict.own:
            print("own red: " + "\n  ".join([""] + verdict.reasons).lstrip("\n "))
        else:
            print(f"base red: every red state is red the same way on {args.base_name}: " + "; ".join(verdict.shared)[:600])
    return 2 if verdict is None else (1 if verdict.own else 0)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    one = sub.add_parser("classify")
    one.add_argument("--head", required=True, type=Path)
    one.add_argument("--base", type=Path)
    one.add_argument("--job", default="")
    one.add_argument("--base-name", default="the base")
    one.add_argument("--workflow", default="", help="workflow name, for the measured base-flake supplement")
    one.add_argument("--flake-state", help="tap-tests/v1 JSON; default: public reconciler snapshot, or TAP_TESTS_STATE")
    one.add_argument("--json", action="store_true")
    tap = sub.add_parser("tap-flaky", help="signature-matched quarantines from a retained webview head-log artifact")
    tap.add_argument("--log-dir", required=True, type=Path)
    tap.add_argument("--workflow", required=True)
    tap.add_argument("--job", required=True)
    tap.add_argument("--flake-state", help="tap-tests/v1 JSON; default: public reconciler snapshot or TAP_TESTS_STATE")
    gallery = sub.add_parser("gallery", help="a gallery health shard's health.json against the base's")
    gallery.add_argument("--head", required=True, type=Path)
    gallery.add_argument("--base", type=Path, action="append", help="a base render's health.json; repeat for several")
    gallery.add_argument("--base-name", default="the base")
    gallery.add_argument("--entries", action="store_true", help="print the entries to replay on the base")
    gallery.add_argument("--states", action="store_true", help="print the red states (entry#variant) to replay on the base")
    gallery.add_argument("--annotate", action="store_true", help="GitHub annotations: base reds warn, own reds fail")
    gallery.add_argument("--json", action="store_true")
    runner = sub.add_parser("runner", help="whether a failed job's red is a lost runner (infra, no verdict)")
    runner.add_argument("--job", required=True, type=Path, help="the job as the Actions jobs API gives it")
    runner.add_argument("--annotations", type=Path, help="its check run's annotations (JSON list)")
    runner.add_argument("--log", type=Path, help="its log, or what its read answered")
    args = parser.parse_args(argv)
    if args.command == "tap-flaky":
        for name in tap_flaky_names(args.log_dir, load_flake_state(args.flake_state, fetch=True),
                                   workflow=args.workflow, job=args.job):
            print(name)
        return 0
    if args.command == "gallery":
        return gallery_main(args)
    if args.command == "runner":
        job = json.loads(args.job.read_text())
        notes = json.loads(args.annotations.read_text()) if args.annotations else ()
        why = lost_runner(job, notes, args.log.read_text(errors="replace") if args.log else None)
        name = job.get("name") or job.get("id")
        if why:
            print(f"infra, not a verdict: '{name}' (job {job.get('id')}) {why}; never the PR's own red; re-run it")
            return 0
        print(f"a verdict: '{name}' (job {job.get('id')}) is {job.get('conclusion')}, not a lost runner")
        return 1
    head = args.head.read_text(errors="replace")
    base = args.base.read_text(errors="replace") if args.base else None
    verdict = classify(head, base, args.job, args.base_name, workflow=args.workflow,
                       flake_state=load_flake_state(args.flake_state, fetch=bool(args.workflow)))
    if args.json:
        print(json.dumps(None if verdict is None else
                         {"own": verdict.own, "reasons": verdict.reasons, "shared": verdict.shared}))
    elif verdict is None:
        print("not a test red: the log names no failing test, crash or cut-short run")
    elif verdict.own:
        print("own red: " + "\n  ".join([""] + verdict.reasons).lstrip("\n "))
    else:
        print("base red: every failing test fails on the base too: " + "; ".join(verdict.shared)[:600])
    return 2 if verdict is None else (1 if verdict.own else 0)


if __name__ == "__main__":
    raise SystemExit(main())
