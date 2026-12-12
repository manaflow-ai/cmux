#!/usr/bin/env python3
"""High-precision static checker for test-code determinism in cmux.

Two principles are enforced:

1. INVERT THE TIME DEPENDENCY. A test must not depend on real wall-clock time.
   Time-driven behavior (timeouts, debounce, retry, animation) is tested by
   injecting a virtual/fake clock the test advances by hand, never by sleeping
   for real and hoping.
2. ASSERT ON CAUSALITY, NOT LATENCY. A correctness test waits ON a real
   completion signal (callback, resumed continuation, fulfilled expectation,
   async-stream yield, posted notification, or a deadline-bounded poll of a real
   state predicate) and asserts a logical invariant. It never waits a fixed
   duration and never asserts on a measured duration.

This checker is deliberately conservative: it flags ONLY unambiguous,
high-confidence flaky primitives so its false-positive rate stays near zero.
A noisy gate gets hated and reverted. When in doubt, it stays silent.

Detectors (all line/regex heuristics, never an AST):

- assert-on-duration: an assertion comparing a wall-clock duration expression
  (elapsed_ms, perf_counter, DispatchTime.now, CACurrentMediaTime,
  .uptimeNanoseconds, monotonic(), a *_ms variable, a `clock.now - start`)
  against a numeric literal or a Swift Duration literal (`.milliseconds(1000)`).
  This is the "assert on latency" ban. It also follows a name: `took =
  time.perf_counter() - started` then `self.assertLess(took, 0.5)` on a later
  line of the same function (Python by indentation; Swift, JS and TS by
  braces). A ratio of two timings (the n-vs-4n scaling check), a bound of 0,
  and a timing that only reaches a log line or a message are not flagged.
- live-network-host: a hardcoded external URL/host driving real network from a
  test (public domain or public IP). Loopback, data:, and 0.0.0.0 are allowed.
- fixed-port-bind: binding/connecting a fixed non-zero port literal for a real
  listener. Port 0 (ephemeral) is allowed.
- sleep-then-assert: a real sleep immediately followed (within 3 non-blank
  lines) by an assertion, where the sleep is NOT a loop body (i.e. not a poll).
  This is the "sleep as synchronization" ban. Deadline-bounded polls and
  scenario-pacing sleeps with no trailing assert are allowed.
- wall-clock-window (JS/TS): the distance between two time stamps compared
  against a named millisecond constant (`now.t - now.input <= INPUT_MS`,
  `Date.now() - start < LEAVE_MS`). The window decides what a test counts
  (whose motion a frame is, how long to watch), not how long anything took,
  so assert-on-duration never sees it: it sits outside the assertion and its
  bound is a constant, not a literal. A busy runner stretches the gaps
  between frames and events past the window. Order by events instead (the
  input the page saw, a frame that holds still, a signal the page emits). A
  fake clock (`time.now()`, `clock.now()`) is allowed.
- yield-count-poll (Swift): `for _ in 0..<N { ... await Task.yield() ... }`
  (N a literal or a named bound such as a `maxYields` parameter) that
  exits on a condition (`break`/`return`) and carries no deadline. N
  yields is however long N reschedules take, so the bound tightens exactly
  when the runner is busy and turns a slow pass into a failure. Loops that
  already check a deadline, drain yields with no condition, or exit only on
  cancellation are allowed.
- git-temp-repo-maintenance: a test that makes git repositories in a
  temporary directory without turning off git's auto maintenance. Since git
  2.47, commit, fetch and clone start `git maintenance run --auto --detach`,
  which can still be writing into `.git` when the test removes the directory
  ("OSError: [Errno 39] Directory not empty: '.git'"). A Python test imports
  tests/git_fixture_env.py; a shell test sources
  scripts/cmux-next/tests/lib/git-fixture.sh (or sets maintenance.auto=false).
  This one is file-level and also scans GIT_FIXTURE_ONLY_ROOTS, as do the
  next two.
- git-fixture-env-dropped: in such a Python test, a whole child environment
  (a dict with PATH or HOME, or a copy of os.environ) built without the
  opt-out: it neither spreads os.environ nor goes through
  git_fixture_env.fixture_env / without_auto_maintenance, or it filters GIT_*
  out of os.environ. Git then runs with auto maintenance on.
- git-bare-repo-unmanaged: a test that makes a bare repository (`git init
  --bare`, `git clone --bare` or `--mirror`) without the helper
  (git_fixture_env.init_repo / clone_repo, shell git_fixture_init /
  git_fixture_clone). Git clears GIT_CONFIG_COUNT before receive-pack, so only
  the bare repository's own config turns maintenance off for a local push.
- predictable-tmp-path: a test (tests/, scripts/**/tests/) or a git hook
  helper (scripts/git-hooks/) writes to, assigns, or joins a fixed name under
  /tmp, /var/tmp, $TMPDIR, ${TMPDIR:-/tmp} or tempfile.gettempdir(). Another
  user on the host can precreate or swap that path: cmux#40871's
  lib/git-fixture.sh took ${TMPDIR:-/tmp}/cmux-git-fixture-$UID-v1.gitconfig,
  and a file planted there with core.hooksPath ran a hook in every fixture
  repo. Make the path with mktemp -d / tempfile.mkdtemp instead.
- exit-trap-reraise-order: an EXIT trap under scripts/cmux-next/tests (its action, the function it names, or the
    variable it expands) that puts the saved status back with a subshell `(exit "$s")` or a status-returning call
    while errexit may still be on, or that runs a cleanup step after re-raising. Under `set -e` the status restore
    ends the trap there, so the caller's cleanup never runs and a failing test leaks its temp repos (cmux#41195 F1).
    Run every cleanup first, then `exit "$s"`; restore $? with a function's `return` only after `set +e`.
    The script is read as commands in the order bash runs them (tests/shell_tree.py): an action word that expands
    when the trap is set ("$a") takes the value assigned before it, one left for exit time ('$a') the last one; a
    function name in any quoting, or through a variable, is that function's body. This holds for `trap` and
    git_fixture_trap_exit alike; an action it cannot resolve (an unassigned or substituted variable), or a file
    the parser cannot read, fails the rule (Codex F1 on cmux#41677; review of cmux#41794).
- git-fixture-exit-trap: a shell test that sources
  scripts/cmux-next/tests/lib/git-fixture.sh and then sets `trap ... EXIT`
  itself. That replaces the helper's EXIT trap, so its private
  GIT_CONFIG_GLOBAL folder is never removed (Codex F2 on cmux#40939:
  web-bundles-readonly-sources.test.sh's `trap cleanup EXIT`). Call
  `git_fixture_trap_exit CMD` instead; it runs CMD after the helper's cleanup.
- git-write-without-fixture: a test (tests/, tests_v2/, scripts/**/tests/)
  that runs a writing git command (init, commit, clone, fetch, push, ...)
  through subprocess or the shell without loading tests/git_fixture_env.py
  or scripts/cmux-next/tests/lib/git-fixture.sh. Loading is code: a Python
  import or loader call (spec_from_file_location, run_path, ...) naming
  git_fixture_env, or a shell `source`/`.` command; a child script in a
  Python string that loads it covers the writes in that string. A comment,
  docstring, echo, string or here-document naming the helper loads nothing
  (Codex F2 on cmux#41447); git-temp-repo-maintenance and
  git-fixture-exit-trap read loads the same way. Shell is read through
  tests/shell_tree.py's command tree, never a regex over text: a source,
  a git command or a `git -c maintenance.auto=false` is a command, and an
  echo's arguments, a string or a here-document body (any delimiter) is
  none. A Python loader is a stdlib one or a function of the file's own
  that calls one (json.loads is none); a child script covers its own span,
  not the rest of its line (review of cmux#41794). A load or an opt-out
  counts only where the parser shows it runs (reviews of cmux#41835 and
  hq#9831): a source in this shell (not behind env, nice or exec), a git
  invocation (a subprocess argv starting with git, or a git wrapper), an
  env passed on with GIT_CONFIG_KEY_n=maintenance.auto and
  GIT_CONFIG_VALUE_n off, a string a shell runs, an assignment in
  assignment position; a function's body runs where it is called, never
  where it is defined. The helper is the one
  place a fixture's git environment is built: it drops what an inherited
  GIT_DIR, GIT_INDEX_FILE, GIT_CONFIG and friends point at (a test run from
  a git hook would otherwise commit into the hook's repository) and turns
  auto maintenance off. Unlike git-temp-repo-maintenance, a temp folder is
  not required and setting maintenance.auto by hand does not count.
- wall-clock-expiry (Rust): a test sets something to expire a few seconds
  or less ahead on the real clock (`now_ms() + 50`, under 10 s) and then waits
  the expiry out on that clock: a `while ... now_ms()` loop, or a sleep at the
  test's own level at least as long as the expiry is ahead. The setup and the
  first check before the wait race the same clock: on a loaded runner the
  thing had expired before the test first looked at it (cmux#41466,
  activity_batch_does_not_keep_expired_parent_relationship). Move a test clock
  past the expiry instead (`store::test_clock::advance`, tokio's start_paused,
  a ManualClock); a test that uses one is not flagged.
- flock-released-by-close (Rust): a test takes `flock(f.as_raw_fd(),
  LOCK_EX)`, frees it only by closing (`drop(f)`, no `LOCK_UN`), and checks at
  once that the lock is free. A test on another thread that starts a process
  copies every open descriptor into the child until its exec closes them, and
  a flock belongs to the open file, so the close leaves the copy holding it
  for that moment (cmux#41466,
  a_held_lock_is_alive_a_free_one_is_dead_and_none_is_no_proof). Unlock with
  `flock(f.as_raw_fd(), LOCK_UN)` before the drop.
- exec-of-a-file-written-in-process (Rust): a test writes a program itself
  (`fs::copy(src, &p)`, `fs::write(&p, ...)`) and then runs it
  (`Command::new(&p)`). While this process holds the write descriptor, a test
  on another thread that starts a process hands a copy of it to that child
  until its exec, and running the program then fails with ETXTBSY ("Text file
  busy"; agent_host::tree's exe_still_names_a_program_whose_file_was_replaced).
  Have a child write it (`cp`, or `sh -c 'cat >"$1"'` as
  cmux-tui's test_exec::write_executable does); a hard link writes nothing.
  Rust files are scanned under RUST_ROOTS, and only their test code: a
  `*_tests.rs`, `tests.rs` or `tests/` file whole, any other file from its first
  `#[cfg(test)]` on. They get only these three rules.
- isolated-import (--strict only): a Python test, run as `python3 -I`, fails to
  import a module that sits beside it or in tests/ (-I puts no script folder on
  sys.path). Each changed test file, and each that loads git_fixture_env, is
  loaded with `python3 -I` without running its tests.

Allowlist (.github/test-determinism-allowlist.txt): one entry per (file, function, rule) with a reason. The
function is the one the finding sits in, as each finding line prints it after "in" (Python `Class.method`,
Swift `Type.method`, a JS test's title path, or <module>), so an entry never hides a new finding in another
function of the same file. --strict fails on an entry no finding matches ("stale entry"). An entry whose reason
starts "hang guard:" is a deadline-only bound, well above any normal run, that turns a hang into a failure, and
says what would hang; every other entry is old debt that tests/test_determinism_allowlist_ratchet.py lets only
shrink.

Usage:
    check-test-determinism.py                 # scan, print findings, exit 0
    check-test-determinism.py --strict        # exit 1 on any non-allowlisted finding or stale entry
    check-test-determinism.py --write-allowlist
    check-test-determinism.py --roots ...     # override scan roots
    check-test-determinism.py --json
    check-test-determinism.py --self-test     # run built-in fixtures
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import sys
import unicodedata
from dataclasses import dataclass, replace
from functools import lru_cache
from typing import Iterable, Optional

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Rust trees: scanned for their `.rs` test code only, and only for RUST_RULES.
RUST_ROOTS: tuple[str, ...] = (
    "cmux-tui/crates",
    "cmux-next-ios/rust",
    "first-party-apps/cloud",
)

DEFAULT_ROOTS: tuple[str, ...] = (
    "Packages",
    "cmux-next-ios",
    "tests",
    "tests_v2",
    "web/tests",
    "webviews/test",
    *RUST_ROOTS,
)

# Scanned only for GIT_FIXTURE_RULES: the other rules were never applied there.
GIT_FIXTURE_ONLY_ROOTS: tuple[str, ...] = ("scripts/cmux-next/tests",)
# Scanned only for predictable-tmp-path, beside tests/ and GIT_FIXTURE_ONLY_ROOTS: every other scripts/**/tests
# folder (found at run time) and the git hook helpers, whose files have no suffix.
PREDICTABLE_TMP_EXTRA_GLOB = "scripts/**/tests"
GIT_HOOKS_ROOT = "scripts/git-hooks"

DEFAULT_ALLOWLIST = ".github/test-determinism-allowlist.txt"

# Only files that look like test code are scanned. Packages/ and cmux-next-ios/
# are broad (sources and tests side by side), so we additionally require a Tests
# path segment for files under them.
TESTS_SEGMENT_ROOTS = ("Packages", "cmux-next-ios")
SCANNED_SUFFIXES = (".swift", ".py", ".sh", ".ts", ".tsx", ".js", ".mjs", ".rs")

IGNORED_PATH_PARTS = (
    "/.build/",
    "/node_modules/",
    "/SourcePackages/",
    "/.ci-source-packages/",
    "/vendor/",
    "/ghostty/",
    "/DerivedData/",
    "/__pycache__/",
)

RULE_ASSERT_ON_DURATION = "assert-on-duration"
RULE_LIVE_NETWORK_HOST = "live-network-host"
RULE_FIXED_PORT_BIND = "fixed-port-bind"
RULE_SLEEP_THEN_ASSERT = "sleep-then-assert"
RULE_YIELD_COUNT_POLL = "yield-count-poll"
RULE_WALL_CLOCK_WINDOW = "wall-clock-window"
RULE_GIT_TEMP_REPO_MAINTENANCE = "git-temp-repo-maintenance"
RULE_GIT_FIXTURE_ENV_DROPPED = "git-fixture-env-dropped"
RULE_GIT_BARE_REPO_UNMANAGED = "git-bare-repo-unmanaged"
RULE_ISOLATED_IMPORT = "isolated-import"
RULE_PREDICTABLE_TMP_PATH = "predictable-tmp-path"
RULE_GIT_FIXTURE_EXIT_TRAP = "git-fixture-exit-trap"
RULE_GIT_WRITE_WITHOUT_FIXTURE = "git-write-without-fixture"
RULE_WALL_CLOCK_EXPIRY = "wall-clock-expiry"
RULE_FLOCK_RELEASED_BY_CLOSE = "flock-released-by-close"
RULE_EXEC_OF_FILE_WRITTEN_IN_PROCESS = "exec-of-a-file-written-in-process"
RULE_EXIT_TRAP_RERAISE_ORDER = "exit-trap-reraise-order"

ALL_RULES = (
    RULE_ASSERT_ON_DURATION,
    RULE_LIVE_NETWORK_HOST,
    RULE_FIXED_PORT_BIND,
    RULE_SLEEP_THEN_ASSERT,
    RULE_YIELD_COUNT_POLL,
    RULE_WALL_CLOCK_WINDOW,
    RULE_GIT_TEMP_REPO_MAINTENANCE,
    RULE_GIT_FIXTURE_ENV_DROPPED,
    RULE_GIT_BARE_REPO_UNMANAGED,
    RULE_ISOLATED_IMPORT,
    RULE_PREDICTABLE_TMP_PATH,
    RULE_GIT_FIXTURE_EXIT_TRAP,
    RULE_GIT_WRITE_WITHOUT_FIXTURE,
    RULE_WALL_CLOCK_EXPIRY,
    RULE_FLOCK_RELEASED_BY_CLOSE,
    RULE_EXEC_OF_FILE_WRITTEN_IN_PROCESS,
    RULE_EXIT_TRAP_RERAISE_ORDER,
)
RUST_RULES = (RULE_WALL_CLOCK_EXPIRY, RULE_FLOCK_RELEASED_BY_CLOSE, RULE_EXEC_OF_FILE_WRITTEN_IN_PROCESS)
GIT_FIXTURE_RULES = (
    RULE_GIT_TEMP_REPO_MAINTENANCE,
    RULE_GIT_FIXTURE_ENV_DROPPED,
    RULE_GIT_BARE_REPO_UNMANAGED,
    RULE_PREDICTABLE_TMP_PATH,
    RULE_GIT_FIXTURE_EXIT_TRAP,
    RULE_EXIT_TRAP_RERAISE_ORDER,
    RULE_GIT_WRITE_WITHOUT_FIXTURE,
)

# ---------------------------------------------------------------------------
# Finding model
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class Finding:
    path: str  # repo-relative posix path
    line: int  # 1-based
    rule: str
    snippet: str
    # The qualified name of the function the line sits in (`TestX.test_y`, `SuiteTests.testZ`, a JS test's
    # title path), or MODULE_SCOPE outside any. The allowlist keys an entry by (path, function, rule).
    function: str = ""

    def key(self) -> tuple[str, str, str]:
        return (self.path, self.function or MODULE_SCOPE, self.rule)

    def format(self) -> str:
        return f"{self.path}:{self.line}: {self.rule} in {self.function or MODULE_SCOPE}: {self.snippet}"

    def to_dict(self) -> dict[str, object]:
        return {
            "path": self.path,
            "line": self.line,
            "rule": self.rule,
            "function": self.function or MODULE_SCOPE,
            "snippet": self.snippet,
        }


@dataclass(frozen=True)
class _CallArgument:
    value_bounds: tuple[int, int]
    label: Optional[str]


@dataclass(frozen=True)
class _ArgvElement:
    value_bounds: tuple[int, int]
    literal: Optional[str]


@dataclass(frozen=True)
class _NetworkTargetSpec:
    verb_pattern: re.Pattern[str]
    positional_index: int
    labels: frozenset[str]


@dataclass(frozen=True)
class _InterpreterSourceSpec:
    executable_pattern: re.Pattern[str]
    source_flag_pattern: re.Pattern[str]
    options_with_values: frozenset[str]


@dataclass(frozen=True)
class _CommandWrapperSpec:
    options_with_values: frozenset[str]
    leading_operands: int = 0
    allows_assignments: bool = False


@dataclass(frozen=True)
class _FluentClientBinding:
    name: str
    kind: str
    binding_indent: str
    binding_brace_depth: Optional[int]
    constructor_end: int
    base_target_bounds: Optional[tuple[int, int]]
    scope_start: int
    scope_end: int
    is_instance_property: bool
    initialization_scope_end: Optional[int]


# ---------------------------------------------------------------------------
# Detector regexes
# ---------------------------------------------------------------------------

# An assertion-introducing token. Covers XCTest, Swift Testing, Python assert /
# unittest, custom `_must`, and `raise ... if` one-liners.
_ASSERT_TOKEN = re.compile(
    r"""(?x)
    \b(
        XCTAssert\w*        # XCTAssertEqual, XCTAssertLessThan, XCTAssertTrue, ...
      | XCTFail
      | \#expect           # Swift Testing
      | \#require
      | assert(?:Equal|Less|Greater|True|False|AlmostEqual)?  # python unittest + bare assert
      | self\.assert\w*
      | expect             # jest / vitest expect(...)
    )\b
    |
    \b\w*_must\w*\b        # custom must-helpers
    """
)

# `raise <Err> if <expr>` one-liner assertion (python).
_RAISE_IF = re.compile(r"\braise\b.+\bif\b")

# Wall-clock / monotonic duration tokens. Presence of one of these inside an
# assertion comparison is the signal.
# A MEASURED wall-clock duration token. The suffix forms (`*_ms`, `*Millis`)
# match a *measured* elapsed variable, not an ALL-CAPS epoch constant such as
# `T0_MS` or `START_EPOCH_MS` (a fixed baseline, deterministic). We therefore
# require the suffix-form identifiers to contain a lowercase letter.
_DURATION_TOKEN = re.compile(
    r"""(?x)
    \b[Ee]lapsed\w*\b
  | \bperf_counter\b
  | \bmonotonic\s*\(
  | \btime\.time\s*\(
  | DispatchTime\.now
  | CACurrentMediaTime
  | CFAbsoluteTimeGetCurrent
  | mach_absolute_time
  | \.uptimeNanoseconds
  | ContinuousClock
  | \bDate\s*\(\s*\)\s*\.timeIntervalSince
  | \b[Dd]uration\w*\b
  | \b(?=\w*[a-z])\w*_ms\b              # measured ms var; ALL-CAPS T0_MS excluded
  | \b(?=\w*[a-z])\w*[Mm]illis\w*\b
  | \b(?=\w*[a-z])\w*[Nn]anos\w*\b
  | \.now(?:\(\))?\s*-\s*\w        # a clock reading minus a start: clock.now - start, Date.now() - t0
    """
)

# A numeric literal (int or float, with optional underscores / suffix).
_NUMERIC_LITERAL = re.compile(r"(?<![\w.])\d[\d_]*(?:\.\d+)?\b")

# A threshold comparison: a relational operator with a numeric literal on one
# side. Excludes arrow functions (=>), equality (==, ===, !=, !==), and JSX/
# generics by requiring a number to sit immediately across the operator.
_DURATION_COMPARE = re.compile(
    r"""(?x)
    \d[\d_]*(?:\.\d+)?\s*(?:<=|>=|<|>)(?![=>])        # 250 < x
  | (?<![<>=!])(?:<=|>=|<|>)(?![=>])\s*\d[\d_]*(?:\.\d+)?  # x < 250
  # A Swift Duration literal: clock.now - start < .milliseconds(1000), .seconds(1) > d
  | (?<![<>=!])(?:<=|>=|<|>)(?![=>])\s*\.(?:nanoseconds|microseconds|milliseconds|seconds)\s*\(\s*\d
  | \.(?:nanoseconds|microseconds|milliseconds|seconds)\s*\(\s*\d[\d_.]*\s*\)\s*(?:<=|>=|<|>)(?![=>])
    """
)

# Real-sleep call sites. Must be a genuine wall-clock sleep. These are all CALL
# forms (`foo.sleep(`, `sleep(`) so a quoted shell command embedded in a string
# literal (e.g. a terminal-parser fixture `consume("... sleep 5 ...")`) never
# matches: `sleep 5` has no following `(` and is not a call.
_SLEEP_CALL = re.compile(
    r"""(?x)
    \btime\.sleep\s*\(
  | \bsleep\s*\(                            # sleep(...) call (C/shell function form)
  | \busleep\s*\(
  | \bnanosleep\s*\(
  | Thread\.sleep\s*\(
  | Task\.sleep\s*\(
  | try\s+await\s+Task\.sleep
  | \basyncio\.sleep\s*\(
  | \bsetTimeout\s*\(                       # JS, when used as a bare delay
    """
)

# The shell BARE-COMMAND sleep form (`sleep 0.3`) has no parentheses, so it can
# only be recognized positionally. It is matched ONLY in shell files: in Swift /
# Python / TS the same character sequence is almost always a quoted string
# literal ("sleep 5" inside a terminal fixture), never a real delay. Requiring
# the bare form to sit at statement start (optionally after `;`, `&&`, `||`, or a
# pipe) keeps it from firing on `"... sleep 5 ..."` substrings.
_SHELL_BARE_SLEEP = re.compile(r"""(?x) (?:^|[;&|]) \s* sleep \s+ [\d.]""")

# Loop-body markers: if the sleep line itself is a loop header or sits in an
# obvious poll, we treat it as an allowed deadline-bounded poll, not a sync hack.
# Swift's `repeat { ... } while cond` puts its condition at the bottom: the `repeat {` line is the header.
_LOOP_HEADER = re.compile(r"^\s*(while|for|until)\b|^\s*repeat\s*\{|\bwhile\s+\[|\bfor\s+\w+\s+in\b")

# A hardcoded public URL. We require a scheme and a dotted host that is NOT
# loopback / private. data: and file: are excluded by requiring http(s).
_URL = re.compile(r"https?://([A-Za-z0-9._-]+)(?::\d+)?")

_AXIOS_METHOD_NAMES = (
    "delete",
    "get",
    "head",
    "options",
    "patchForm",
    "patch",
    "postForm",
    "post",
    "putForm",
    "put",
    "request",
)
_HTTPX_METHOD_NAMES = (
    "delete",
    "get",
    "head",
    "options",
    "patch",
    "post",
    "put",
    "request",
    "stream",
)
_AXIOS_METHOD_PATTERN = "(?:" + "|".join(_AXIOS_METHOD_NAMES) + ")"
_HTTPX_METHOD_PATTERN = "(?:" + "|".join(_HTTPX_METHOD_NAMES) + ")"

# A network-driving verb. We only flag a public URL when the SAME line also
# invokes one of these, so URLs used as string fixtures (markdown builders,
# canonical-URL assertions, toContain/toStartWith) are not false positives.
_NETWORK_VERB = re.compile(
    rf"""(?x)
    \bfetch\s*\(
  | \baxios\.create\s*\(
  | \baxios(?:\.{_AXIOS_METHOD_PATTERN})?\s*\(
  | \b(?:request|got|superagent|undici)\s*\(
  | \bhttp[sx]?\.(?:get|post|request)\s*\(
  | \bXMLHttpRequest\b
  | \.open\s*\(                                  # XMLHttpRequest.open(method, url)
  | \brequests\.(?:get|post|put|delete|head|request)\s*\(
  | \burllib3.*\.request\s*\(
  | \burllib\b
  | \burlopen\s*\(
  | \bhttpx\.(?:Client|AsyncClient)\s*\(
  | \bhttpx\.{_HTTPX_METHOD_PATTERN}\s*\(
  | \bsession\.(?:get|post|request)\s*\(
  | \bcurl\b
  | \bWebSocket\s*\(
    """
)

_NETWORK_TARGET_LABELS = frozenset({"uri", "url"})
_NETWORK_BASE_TARGET_LABELS = frozenset({"base_url", "baseurl"})
_NETWORK_TARGET_SPECS = (
    _NetworkTargetSpec(
        verb_pattern=re.compile(
            r"\.open\s*\("
            r"|httpx.*\.(?:request|stream)\s*\("
            r"|(?:requests|session).*\.request\s*\("
        ),
        positional_index=1,
        labels=_NETWORK_TARGET_LABELS,
    ),
    _NetworkTargetSpec(
        verb_pattern=re.compile(r"urllib3.*\.request\s*\("),
        positional_index=1,
        labels=_NETWORK_TARGET_LABELS,
    ),
    _NetworkTargetSpec(
        verb_pattern=re.compile(r".*", re.DOTALL),
        positional_index=0,
        labels=_NETWORK_TARGET_LABELS,
    ),
)
_FLUENT_TERMINAL_CALLS = {
    "axios": re.compile(rf"\s*\.\s*{_AXIOS_METHOD_PATTERN}\s*\("),
    "httpx": re.compile(rf"\s*\.\s*{_HTTPX_METHOD_PATTERN}\s*\("),
}
_FLUENT_CLIENT_ASSIGNMENT = re.compile(
    r"""(?mx)
    (?:^|[;\n{])
    (?P<indent>[ \t]*)
    (?P<modifiers>
        (?:(?:abstract|accessor|declare|export|override|private|protected|public|readonly|static)\s+)*
    )
    (?:(?P<declaration>const|let|var)\s+)?
    (?P<binding>
        \#?[A-Za-z_$][A-Za-z0-9_$]*
        (?:\s*\.\s*[A-Za-z_$][A-Za-z0-9_$]*)*
    )
    [!?]?
    (?:\s*:\s*[^=\n;]+)?
    \s*=\s*(?:\(\s*)*\Z
    """
)

# Shell-string launchers evaluate their first argument as source.
_SHELL_CALL_LAUNCHER = re.compile(
    r"""(?x)
    \bos\.(?:system|popen)\s*\(
  | \bsubprocess\.get(?:status)?output\s*\(
  | (?<![A-Za-z0-9_.])(?:eval|execSync|execaCommand|execaCommandSync)\s*\(
  | \b(?:childProcess|child_process)\.(?:exec|execSync)\s*\(
    """
)

# Argv launchers execute only their command position. Later quoted arguments
# may be fixtures or rendered text and must not be promoted to shell source.
_ARGV_CALL_LAUNCHER = re.compile(
    r"""(?x)
    \bsubprocess\.(?:run|call|check_call|check_output|Popen)\s*\(
  | (?<![A-Za-z0-9_.])(?:execFile|execFileSync|spawn|spawnSync|execa)\s*\(
  | \b(?:childProcess|child_process)\.(?:execFile|execFileSync|spawn|spawnSync)\s*\(
  | (?P<bun>\bBun\.spawn(?:Sync)?\s*\()
    """
)

_PYTHON_EXEC_CALL_LAUNCHER = re.compile(
    r"(?<![A-Za-z0-9_.])exec\s*\("
)

_ARGV_COMMAND_LABELS = frozenset({"args"})
_BUN_OBJECT_COMMAND_LABELS = frozenset({"cmd"})
_SHELL_MODE_LABELS = frozenset({"shell"})
_NO_ARGUMENT_LABELS: frozenset[str] = frozenset()
_JAVASCRIPT_SUFFIXES = frozenset(
    {".cjs", ".cts", ".js", ".jsx", ".mjs", ".mts", ".ts", ".tsx"}
)
_JAVASCRIPT_REGEX_PREFIX_KEYWORDS = frozenset(
    {
        "await",
        "case",
        "delete",
        "do",
        "else",
        "in",
        "instanceof",
        "of",
        "return",
        "throw",
        "typeof",
        "void",
        "yield",
    }
)

_SHELL_COMMAND_FLAG = re.compile(r"^(?:-[A-Za-z]*c[A-Za-z]*|--command)$")
_SHELL_OPTIONS_WITH_VALUES = frozenset(
    {"+O", "+o", "-O", "-o", "--init-file", "--profile", "--rcfile"}
)
_SHELL_SOURCE_SPEC = _InterpreterSourceSpec(
    executable_pattern=re.compile(r"^(?:bash|dash|fish|ksh|sh|zsh)$"),
    source_flag_pattern=_SHELL_COMMAND_FLAG,
    options_with_values=_SHELL_OPTIONS_WITH_VALUES,
)
_PYTHON_SOURCE_SPEC = _InterpreterSourceSpec(
    executable_pattern=re.compile(
        r"^(?:python(?:\d+(?:\.\d+)*t?)?|pypy(?:\d+(?:\.\d+)*)?)$"
    ),
    source_flag_pattern=re.compile(r"^-c$"),
    options_with_values=frozenset({"-W", "-X", "--check-hash-based-pycs"}),
)
_NODE_SOURCE_SPEC = _InterpreterSourceSpec(
    executable_pattern=re.compile(r"^(?:bun|node|nodejs)$"),
    source_flag_pattern=re.compile(r"^(?:-e|--eval|-p|--print)$"),
    options_with_values=frozenset(
        {
            "-C",
            "-r",
            "--conditions",
            "--env-file",
            "--env-file-if-exists",
            "--icu-data-dir",
            "--import",
            "--input-type",
            "--loader",
            "--openssl-config",
            "--require",
            "--title",
        }
    ),
)
_INTERPRETER_SOURCE_SPECS = (
    _SHELL_SOURCE_SPEC,
    _PYTHON_SOURCE_SPEC,
    _NODE_SOURCE_SPEC,
)

# Locate a shell program outside shell source; `_interpreter_command_source_bounds`
# owns option parsing and identifies the exact word consumed by -c/-lc/--command.
_SHELL_COMMAND_LAUNCHER = re.compile(
    r"""(?x)
    (?<![A-Za-z0-9_.-])
    (?:/(?:usr/)?bin/)?
    (?:bash|dash|fish|ksh|sh|zsh)
    \b
    """
)

_SHELL_EVAL_LAUNCHER = re.compile(
    r"(?x)(?<![A-Za-z0-9_.-])eval\s+(?:--\s+)?"
)

# Private / loopback hostnames and IPs that are NOT live network.
_PRIVATE_HOST = re.compile(
    r"""(?xi)
    ^localhost$
  | ^127\.\d+\.\d+\.\d+$
  | ^0\.0\.0\.0$
  | ^::1$
  | ^10\.\d+\.\d+\.\d+$
  | ^192\.168\.\d+\.\d+$
  | ^172\.(?:1[6-9]|2\d|3[01])\.\d+\.\d+$
  | ^[A-Za-z0-9._-]*\.local$
  | ^[A-Za-z0-9._-]*\.test$
  | ^[A-Za-z0-9._-]*\.example$        # example.test style placeholders without TLD dot
  | ^example\.(?:com|org|net)$        # RFC 2606 reserved, safe placeholders
  | ^[A-Za-z0-9._-]*\.invalid$
    """
)

# A bare public IPv4 literal (used outside a URL), e.g. connect("8.8.8.8", ...).
_PUBLIC_IP = re.compile(r"(?<![\d.])((?:\d{1,3})\.(?:\d{1,3})\.(?:\d{1,3})\.(?:\d{1,3}))(?![\d.])")

# Fixed-port bind / connect. We require a verb that takes an ADDRESS (bind /
# connect / connect_ex / createServer.listen(port)). We deliberately exclude the
# POSIX `listen(fd, backlog)` syscall: its second arg is a connection backlog,
# not a port, so `listen(fd, 1)` must not be read as a host/port tuple.
_BIND_VERB = re.compile(r"\b(bind|connect|connect_ex|createServer)\b")
# host+port tuple where the host is a STRING or an address-like identifier. We
# require the host to be quoted OR a known address name so `listen(fd, 1)`-style
# (fd, backlog) pairs and arbitrary two-arg calls do not match.
_HOST_PORT_TUPLE = re.compile(
    r"""(?x)
    \(\s*
    (?:
        ["'][^"']*["']                    # quoted host: ('127.0.0.1', 8080)
      | (?:host|addr|address|ip|HOST|ADDR|bindHost|listenHost)\w*   # named address var
    )
    \s*,\s*
    (\d+)                                 # port literal -> group 1
    \s*[\),]
    """
)
# NOTE: we intentionally do NOT match a single-arg `.listen(N)` form. In Python
# (the bulk of these tests) `sock.listen(backlog)` takes a connection backlog,
# not a port, so flagging it produces false positives. A real fixed-port bind
# always names the address: `bind(("host", PORT))`, which the tuple form catches.


# ---------------------------------------------------------------------------
# Per-line / per-file detectors
# ---------------------------------------------------------------------------


def _strip_comment(line: str, path_suffix: str) -> str:
    """LINE without its comments, as the lexer reads the line on its own (`_code_lines` reads a whole file)."""
    if "#" not in line and "/" not in line:
        return line
    comments = _source_lexical_positions(line, path_suffix)[1]
    if not any(comments):
        return line
    return "".join(character for character, comment in zip(line, comments) if not comment)


# The last whole file the lexer read: scan_text's passes (comments, blocks, function names) share one lexing.
_LAST_WHOLE_TEXT: list[tuple[str, str, tuple[bytes, bytes, tuple[int, ...]]]] = []


def _whole_text_positions(text: str, path_suffix: str) -> tuple[bytes, bytes, tuple[int, ...]]:
    """`_lexical_positions_and_unresolved` over a whole file, shared by the passes over that file."""
    if _LAST_WHOLE_TEXT and _LAST_WHOLE_TEXT[0][0] is text and _LAST_WHOLE_TEXT[0][1] == path_suffix:
        return _LAST_WHOLE_TEXT[0][2]
    positions = _lexical_positions_and_unresolved(text, path_suffix)
    _LAST_WHOLE_TEXT[:] = [(text, path_suffix, positions)]
    return positions


def _code_lines(text: str, path_suffix: str) -> list[str]:
    """TEXT's lines (`str.splitlines`) without comments, by the lexer over the whole text: a block comment is
    gone from every line it spans, and a comment marker inside a string (one-line or multi-line) stays."""
    comments = _whole_text_positions(text, path_suffix)[1]
    lines = text.splitlines()
    if not any(comments):
        return lines
    code: list[str] = []
    offset = 0
    for line, with_end in zip(lines, text.splitlines(keepends=True)):
        line_comments = comments[offset : offset + len(line)]
        code.append(
            line
            if not any(line_comments)
            else "".join(character for character, comment in zip(line, line_comments) if not comment)
        )
        offset += len(with_end)
    return code


def _is_assertion_line(line: str) -> bool:
    return bool(_ASSERT_TOKEN.search(line) or _RAISE_IF.search(line))


def _python_f_string_starts_at(line: str, quote_index: int) -> bool:
    # A string prefix is at most two characters. Inspect only that local token:
    # searching the entire preceding source for every quote makes a whole-file
    # lexical pass quadratic on large test fixtures.
    for prefix_length, valid_prefixes in ((2, ("fr", "rf")), (1, ("f",))):
        prefix_start = quote_index - prefix_length
        if prefix_start < 0:
            continue
        if line[prefix_start:quote_index].lower() not in valid_prefixes:
            continue
        if prefix_start > 0:
            previous = line[prefix_start - 1]
            if previous.isascii() and (previous.isalnum() or previous == "_"):
                continue
        return True
    return False


def _quote_delimiter_at(line: str, quote_index: int) -> str:
    quote = line[quote_index]
    triple = quote * 3
    return triple if line.startswith(triple, quote_index) else quote


# Whole-file network candidates are one-shot inputs whose source keys dominate
# cache memory. Cache only small repeated launcher/chunk inputs.
_LEXER_CACHE_SOURCE_LIMIT = 16 * 1024
_C_STYLE_BLOCK_COMMENT_SUFFIXES = frozenset(
    {".swift", ".ts", ".tsx", ".js", ".mjs"}
)


def _line_comment_marker_length(
    source: str,
    index: int,
    path_suffix: str,
) -> int:
    if path_suffix in (".py", ".sh"):
        if source[index] != "#":
            return 0
        if path_suffix == ".sh" and index > 0:
            previous = source[index - 1]
            if not (previous.isspace() or previous in ";|&()<>\n"):
                return 0
        return 1
    return 2 if source.startswith("//", index) else 0


_JAVASCRIPT_CONTROL_HEAD_KEYWORDS = frozenset({"if", "while", "for", "with"})
# A `{` after one of these opens an expression (an object literal or a function body's value), so a slash after its
# `}` divides; after a block keyword it opens a block, so a slash after its `}` starts a regex literal.
_JAVASCRIPT_EXPRESSION_KEYWORDS = frozenset(
    {"await", "delete", "in", "instanceof", "new", "of", "return", "throw", "typeof", "void", "yield"}
)
# `break` and `continue` take only a label name, never a `{`: one after them starts the next statement, a block.
_JAVASCRIPT_BLOCK_KEYWORDS = frozenset({"break", "continue", "do", "else", "finally", "try"})
# Restricted productions: a line terminator after these ends the statement (automatic semicolon insertion). TypeScript's
# parser reads `throw` the same way (it reports the line break, and parses no operand).
_JAVASCRIPT_ASI_KEYWORDS = frozenset({"return", "throw", "yield"})
_JAVASCRIPT_LINE_TERMINATOR = re.compile("[\n\r\u2028\u2029]")
# Heads after whose `)` a `{` opens a block (a statement's body): the control heads, `switch` and `catch`.
_JAVASCRIPT_BLOCK_HEAD_KEYWORDS = _JAVASCRIPT_CONTROL_HEAD_KEYWORDS | {"switch", "catch"}


# ECMAScript IdentifierStart is Unicode ID_Start, `$` and `_`; IdentifierPart adds ID_Continue, U+200C (ZWNJ) and
# U+200D (ZWJ). Python's own rule (XID, and no ZWNJ or ZWJ) differs, so these follow Unicode's definitions: ID_Start
# is the letter categories, Nl and Other_ID_Start; ID_Continue adds Mn, Mc, Nd, Pc and Other_ID_Continue.
_UNICODE_ID_START_CATEGORIES = frozenset({"Lu", "Ll", "Lt", "Lm", "Lo", "Nl"})
_UNICODE_ID_CONTINUE_CATEGORIES = _UNICODE_ID_START_CATEGORIES | {"Mn", "Mc", "Nd", "Pc"}
_UNICODE_OTHER_ID_START = frozenset("\u1885\u1886\u2118\u212e\u309b\u309c")
_UNICODE_OTHER_ID_CONTINUE = frozenset("\u00b7\u0387\u1369\u136a\u136b\u136c\u136d\u136e\u136f\u1370\u1371\u19da")
_UNICODE_PATTERN_SYNTAX_IN_ID = frozenset("\u2e2f")  # Lm, but Pattern_Syntax: never in an identifier


def _javascript_identifier_start(character: str) -> bool:
    """Whether CHARACTER starts a JavaScript identifier (ECMAScript IdentifierStart: ID_Start, `$` or `_`)."""
    if character.isascii():
        return character.isalpha() or character in "_$"
    if character in _UNICODE_PATTERN_SYNTAX_IN_ID:
        return False
    return unicodedata.category(character) in _UNICODE_ID_START_CATEGORIES or character in _UNICODE_OTHER_ID_START


def _javascript_identifier_character(character: str) -> bool:
    """Whether CHARACTER continues a JavaScript identifier (ECMAScript IdentifierPart: ID_Continue, `$`, `_`,
    U+200C or U+200D): `πif` and `x\u200cif` are one name each, not a name and the keyword `if`."""
    if character.isascii():
        return character.isalnum() or character in "_$"
    if character in "\u200c\u200d" or character in _UNICODE_OTHER_ID_START or character in _UNICODE_OTHER_ID_CONTINUE:
        return True
    if character in _UNICODE_PATTERN_SYNTAX_IN_ID:
        return False
    return unicodedata.category(character) in _UNICODE_ID_CONTINUE_CATEGORIES


# ECMAScript WhiteSpace (tab, VT, FF, space, U+00A0, U+FEFF and every Zs) and LineTerminator.
def _javascript_is_blank(character: str) -> bool:
    return character in "\t\v\f \u00a0\ufeff\n\r\u2028\u2029" or (
        not character.isascii() and unicodedata.category(character) == "Zs"
    )


def _javascript_skip_blanks(source: str, index: int) -> int:
    while index < len(source) and _javascript_is_blank(source[index]):
        index += 1
    return index


def _javascript_skip_trivia(source: str, index: int) -> int:
    """INDEX moved past blanks and comments (`/* */`, and `//` up to its line terminator), as a parser's lookahead
    skips them: `<T /*doc*/ extends U>` and `(x: T) /*m*/ => x` read as if the comments were not there."""
    while True:
        index = _javascript_skip_blanks(source, index)
        if source.startswith("/*", index):
            close = source.find("*/", index + 2)
            if close < 0:
                return len(source)
            index = close + 2
        elif source.startswith("//", index):
            line_end = _JAVASCRIPT_LINE_TERMINATOR.search(source, index + 2)
            index = line_end.start() if line_end else len(source)
        else:
            return index


_JAVASCRIPT_TYPE_LOOKAHEAD = 2000
_JAVASCRIPT_CLOSERS = {"(": ")", "[": "]", "{": "}", "<": ">"}


# Whether a type-parameter lookahead is running: the lookahead lexes its window, and a `<Name extends` in that window
# must not start another lookahead, or n generic arrows in a row cost 2^n - 1 of them (review of #41464, F1). Inside a
# lookahead such a `<` is unresolved: an arrow nested in another's lookahead leaves the outer one undecided.
_JAVASCRIPT_LOOKAHEAD_ACTIVE = False
# What the parameter walk returns when a closer does not match its opener: no parameter list TypeScript would parse.
_JAVASCRIPT_PARAMETERS_MISMATCH = -2


def _javascript_expression_starts_after(
    source: str, index: int, executable: bytes, comments: bytes
) -> bool:
    """Whether an expression starts at INDEX: the code token before it is an operator or an opener, not an operand
    (a name, a literal or a closer)."""
    previous = index - 1
    while previous >= 0 and (comments[previous] or _javascript_is_blank(source[previous])):
        previous -= 1
    if previous < 0:
        return True
    if not executable[previous]:
        return False  # a literal's end
    return source[previous] in "=(,?:[{!&|+-*%^~;<>"


def _javascript_angle_is_type_parameters(source: str, index: int) -> Optional[bool]:
    """Whether the `<` at INDEX opens a generic arrow's type parameters, the way TypeScript reads a .tsx file: the
    list closes with `>`, then a parenthesized parameter list, then `=>` or a `:` return type. None when the text
    cannot tell.

    The text within reach after the `<` is read by the lexer itself, as .tsx, so a `//`, `/*`, quote or bracket inside
    a regex, string, template, comment or JSX element there is that literal's text: in `<T extends U>(x = /[//]/) => x`
    the regex's `//` hides no `)`, and in `(x = <div></div>)` the closing tag's slash opens no regex. Only code tokens
    count as brackets. That lex starts no lookahead of its own (`_JAVASCRIPT_LOOKAHEAD_ACTIVE`): each `<` costs one
    lex of a bounded window, so a file costs time linear in its size.

    In the type parameter list `<` and `>` are brackets (a type holds no comparison), and an unresolved slash makes it
    no list (a type holds no regex and no division: `<Tile extends {...p} />` is a tag). In the parameter list `<` and
    `>` inside a default value (after `=`, up to its `,`) compare (`${a < b}`) or delimit JSX, and close nothing;
    elsewhere (a type annotation, a binding pattern) they are a type's brackets. A closer that does not match its
    opener (`({a < b})`: no parameter list), an unresolved token, or a nested arrow's `<`, makes the answer None."""
    global _JAVASCRIPT_LOOKAHEAD_ACTIVE
    # The `<` itself is left out (a blank in its place keeps the offsets): read, it would ask this lookahead again.
    window = " " + source[index + 1 : index + _JAVASCRIPT_TYPE_LOOKAHEAD]
    _JAVASCRIPT_LOOKAHEAD_ACTIVE = True
    try:
        executable, comments, unresolved = _lexical_positions_and_unresolved(window, ".tsx")
    finally:
        _JAVASCRIPT_LOOKAHEAD_ACTIVE = False
    first_unresolved = min(unresolved, default=len(window))

    def type_parameters_end() -> Optional[int]:
        # Just past the `>` that closes the list; -1 when it is not within reach, None when a nested arrow's `<`
        # (unresolved in this lex) comes first.
        stack = [">"]
        position = 1
        while position < len(window):
            if position == first_unresolved:
                return None if window[position] == "<" else -1
            character = window[position]
            if not executable[position]:
                pass
            elif window.startswith("=>", position):
                position += 2  # a function type's arrow closes no `<`
                continue
            elif character in _JAVASCRIPT_CLOSERS:
                stack.append(_JAVASCRIPT_CLOSERS[character])
            elif character == stack[-1]:
                stack.pop()
                if not stack:
                    return position + 1
            position += 1
        return -1

    def parameters_end(start: int) -> Optional[int]:
        # Just past the `)` that closes the list at START; -1 when it is not within reach, None when an unresolved
        # token comes first, _JAVASCRIPT_PARAMETERS_MISMATCH when a closer does not match its opener.
        frames = [[")", False]]  # [closer, inside a default value]
        position = start + 1
        while position < len(window):
            if position == first_unresolved:
                return None
            character = window[position]
            if not executable[position]:
                pass
            elif window.startswith("=>", position):
                position += 2
                continue
            elif character == "<" and frames[-1][0] != ">" and any(in_default for _, in_default in frames):
                # In a default value a `<` where an expression starts and that opens no JSX tag opens a nested
                # arrow's type parameters (`<V,>`, `<V = W>`); after an operand it compares, and closes nothing.
                # (A nested `<V extends W>` was left unresolved by the lex, so the walk never gets here with one.)
                if _javascript_expression_starts_after(
                    window, position, executable, comments
                ) and not _javascript_jsx_tag_opens_at(window, position):
                    frames.append([">", False])
            elif character == ">" and frames[-1][0] != ">" and any(in_default for _, in_default in frames):
                pass
            elif character in _JAVASCRIPT_CLOSERS:
                frames.append([_JAVASCRIPT_CLOSERS[character], False])
            elif character in ")]}>":
                if character != frames[-1][0]:
                    return _JAVASCRIPT_PARAMETERS_MISMATCH
                frames.pop()
                if not frames:
                    return position + 1
            elif character == "=" and window[position + 1 : position + 2] != "=" and window[position - 1] not in "=!":
                frames[-1][1] = True
            elif character == ",":
                frames[-1][1] = False
            position += 1
        return -1

    def skip_trivia(position: int) -> int:
        while position < len(window) and (comments[position] or _javascript_is_blank(window[position])):
            position += 1
        return position

    close = type_parameters_end()
    if close is None or close < 0:
        return None if close is None else False
    params = skip_trivia(close)
    if not window.startswith("(", params):
        return False
    params_end = parameters_end(params)
    if params_end is None or params_end == _JAVASCRIPT_PARAMETERS_MISMATCH:
        return None
    if params_end < 0:
        return False
    return window.startswith(("=>", ":"), skip_trivia(params_end))


def _javascript_jsx_tag_opens_at(source: str, index: int, path_suffix: str = ".tsx") -> Optional[bool]:
    """Whether the `<` at INDEX reads as a JSX open tag or fragment where an expression may start: `<>` or `<Name`,
    unless the name is followed by `=` or `,` (`<T = V>`, `<T,>`: type parameters), or by `extends` that opens a
    generic arrow's type parameters (`<T extends U>(x) => x`). An attribute named `extends`, bare or with a value
    (`<Tile extends {...p} />`, `<div extends="x">`), keeps the tag. Blanks are ECMAScript's (U+00A0 included), and
    a comment between the name and what follows is skipped (`<T /*doc*/ extends U>`). None when the type-parameter
    lookahead cannot tell, or runs inside another one. Only a .tsx file has type parameters: in a .js or .jsx file
    `<Tile extends U>` is always a tag."""
    after = index + 1
    if after >= len(source):
        return False
    if source[after] == ">":
        return True
    if not _javascript_identifier_start(source[after]):
        return False
    end = after + 1
    while end < len(source) and _javascript_identifier_character(source[end]):
        end += 1
    end = _javascript_skip_trivia(source, end)
    if source.startswith(("=", ","), end):
        return False
    if source.startswith("extends", end) and not (
        end + 7 < len(source) and _javascript_identifier_character(source[end + 7])
    ):
        rest = _javascript_skip_trivia(source, end + 7)
        if source.startswith("=", rest) and not source.startswith(("==", "=>"), rest):
            return True  # `extends="x"`: an attribute
        if path_suffix != ".tsx":
            return True
        if _JAVASCRIPT_LOOKAHEAD_ACTIVE:
            return None
        type_parameters = _javascript_angle_is_type_parameters(source, index)
        return None if type_parameters is None else not type_parameters
    return True


def _javascript_word_before(source: str, end: int, comments: bytearray) -> tuple[str, int]:
    """The identifier or keyword that ends just before END (skipping blanks and comments), and where it starts;
    ("", END) when there is none."""
    previous = end - 1
    while previous >= 0 and (_javascript_is_blank(source[previous]) or comments[previous]):
        previous -= 1
    start = previous + 1
    while start > 0 and _javascript_identifier_character(source[start - 1]):
        start -= 1
    return source[start : previous + 1], start


def _javascript_is_keyword_at(source: str, start: int, comments: bytearray) -> bool:
    """Whether the word starting at START is a keyword by position: not a private name (`#if`) and not a member
    name after `.` or `?.` (`x.if`, `x?.return`)."""
    if start > 0 and source[start - 1] == "#":
        return False
    before = start - 1
    while before >= 0 and (_javascript_is_blank(source[before]) or comments[before]):
        before -= 1
    return not (before >= 0 and source[before] == ".")


def _javascript_paren_closes_control_head(
    source: str,
    close: int,
    executable: bytearray,
    comments: bytearray,
) -> Optional[bool]:
    """Whether the `)` at CLOSE ends the head of an `if`, `while`, `for` (also `for await`) or `with`, after which a
    statement (and so a regex literal) starts. None when its `(` is not in SOURCE (the text starts inside the
    parentheses): undecidable."""
    depth = 0
    index = close
    while index >= 0:
        if executable[index]:
            character = source[index]
            if character == ")":
                depth += 1
            elif character == "(":
                depth -= 1
                if depth == 0:
                    break
        index -= 1
    if index < 0:
        return None
    return _javascript_paren_head_keyword(source, index, comments) in _JAVASCRIPT_CONTROL_HEAD_KEYWORDS


def _javascript_paren_head_keyword(source: str, open_paren: int, comments: bytearray) -> str:
    """The statement keyword whose head the `(` at OPEN_PAREN opens (`if`, `for` also as `for await`, `switch`, ...),
    or "" when that `(` follows no keyword: a call (`f(`, `πif(`, `this.#if(`, `x.if(`) or a group."""
    word, start = _javascript_word_before(source, open_paren, comments)
    if word == "await":
        word, start = _javascript_word_before(source, start, comments)
        if word != "for":
            return ""
    if not word or not _javascript_is_keyword_at(source, start, comments):
        return ""
    return word


def _javascript_matching_open(
    source: str, close: int, opening: str, closing: str, executable: bytearray
) -> int:
    """The offset of the executable OPENING that the executable CLOSING at CLOSE ends, or -1 when it is not in
    SOURCE."""
    depth = 0
    index = close
    while index >= 0:
        if executable[index]:
            character = source[index]
            if character == closing:
                depth += 1
            elif character == opening:
                depth -= 1
                if depth == 0:
                    return index
        index -= 1
    return -1


def _javascript_brace_closes_block(
    source: str, close: int, executable: bytearray, comments: bytearray
) -> Optional[bool]:
    """Whether the `}` at CLOSE ends a block (a slash after it starts a regex literal), not an object literal or
    another expression (a slash after it divides), by the token before its `{`. None when the text cannot tell:
    its `{` is not in SOURCE, or follows a `:` (a label's or a case's block, or an object's value), a `)` other than
    a statement head's, a word, a string, or anything else not listed here."""
    open_brace = _javascript_matching_open(source, close, "{", "}", executable)
    if open_brace < 0:
        return None
    previous = open_brace - 1
    while previous >= 0 and (_javascript_is_blank(source[previous]) or comments[previous]):
        previous -= 1
    if previous < 0:
        return True
    character = source[previous]
    if not executable[previous]:
        # `${ {} / 2 }`: the `{` of a template's field opens an expression.
        if character == "{" and previous > 0 and source[previous - 1] == "$":
            return False
        return None
    if character in "{};":
        return True
    if character == ">" and previous > 0 and source[previous - 1] == "=" and executable[previous - 1]:
        return True
    if character == ")":
        head_open = _javascript_matching_open(source, previous, "(", ")", executable)
        if head_open < 0:
            return None
        if _javascript_paren_head_keyword(source, head_open, comments) in _JAVASCRIPT_BLOCK_HEAD_KEYWORDS:
            return True
        return None
    if _javascript_identifier_character(character):
        word, start = _javascript_word_before(source, previous + 1, comments)
        if not _javascript_is_keyword_at(source, start, comments):
            return None
        if word in _JAVASCRIPT_ASI_KEYWORDS and _JAVASCRIPT_LINE_TERMINATOR.search(source, start + len(word), open_brace):
            # `return`, `yield` and `throw` take no line terminator before their operand: a semicolon is inserted,
            # and the `{` on the next line opens a block (a terminator inside a comment between counts too).
            return True
        if word in _JAVASCRIPT_EXPRESSION_KEYWORDS:
            return False
        if word in _JAVASCRIPT_BLOCK_KEYWORDS:
            return True
        return None
    if character in "=([,?+-*/%<>&|^!~":
        return False
    return None


def _javascript_regex_literal_starts_at(
    source: str,
    index: int,
    executable: bytearray,
    comments: bytearray,
) -> Optional[bool]:
    """Return whether a slash starts a JavaScript regex literal, or None when the text cannot tell.

    A slash after a `}` starts a regex literal when the `}` ends a block (`if (a) {} /x/.test(s)`) and divides when
    it ends an object (`a = {} / 2`), by the token before its `{` (`_javascript_brace_closes_block`). Undecidable:
    a `}` whose `{` follows a `:` (a label's block or an object's value), a word or a `)` other than a statement
    head's, and a `)` or `}` whose opener the text does not hold. The lexer never guesses there: it records the
    slash as unresolved (see `_lexical_positions_and_unresolved`).
    """
    previous = index - 1
    while previous >= 0 and (
        _javascript_is_blank(source[previous]) or comments[previous]
    ):
        previous -= 1
    if previous < 0:
        return True

    character = source[previous]
    # A literal (string, template, or prior regex) ends an expression. Its
    # delimiter is deliberately non-executable in the lexical mask. The one
    # opening delimiter that can prefix a regex is a template's `${` field.
    if not executable[previous]:
        return (
            character == "{"
            and previous > 0
            and source[previous - 1] == "$"
        )

    if _javascript_identifier_character(character):
        token, token_start = _javascript_word_before(source, previous + 1, comments)
        if not _javascript_is_keyword_at(source, token_start, comments):
            return False
        return token in _JAVASCRIPT_REGEX_PREFIX_KEYWORDS

    if character == ")":
        return _javascript_paren_closes_control_head(source, previous, executable, comments)
    if character == "}":
        # A JSX tag's `/>` and `</` never get here: the lexer reads a JSX element (in .js, .jsx and .tsx) as its own
        # context, so a slash after a `}` or a `<` is a regex literal or a division.
        return _javascript_brace_closes_block(source, previous, executable, comments)
    if character in "]'\"`.":
        return False
    if (
        character in "+-"
        and previous > 0
        and source[previous - 1] == character
        and executable[previous - 1]
    ):
        return False
    if character == "!":
        # A `!` right after a name, `)` or `]` is TypeScript's postfix non-null assertion (`value!`), and so is each
        # `!` of a run of them (`value!!`): the expression is complete. After a keyword (`return!x`) it is the prefix
        # not.
        bangs = previous
        while bangs > 0 and source[bangs - 1] == "!" and executable[bangs - 1]:
            bangs -= 1
        if bangs > 0 and executable[bangs - 1]:
            before = source[bangs - 1]
            if before in ")]":
                return False
            if _javascript_identifier_character(before):
                word, start = _javascript_word_before(source, bangs, comments)
                return _javascript_is_keyword_at(source, start, comments) and word in _JAVASCRIPT_REGEX_PREFIX_KEYWORDS
    return True


# Where each lexer context can next do anything but carry on: the run up to it is all one kind (code, literal
# text or comment), marked in one step. Without these the lexer is a Python loop over every character.
_LEXER_CODE_STOP = re.compile(r"[/#'\"`\\$]")
_LEXER_EXPRESSION_STOP = re.compile(r"[/#'\"`\\$(){}]")
# In a .js, .jsx or .tsx file a `<` may open a JSX element, so code also stops there.
_LEXER_JSX_CODE_STOP = re.compile(r"[/#'\"`\\$<]")
_LEXER_JSX_EXPRESSION_STOP = re.compile(r"[/#'\"`\\$(){}<]")
# A JSX element's children are text up to a `{` hole of code or a `<` (a nested element or the closing tag).
_LEXER_JSX_CHILDREN_STOP = re.compile(r"[{<]")
# Inside a JSX open tag: names, `=`, `.`, `:`, `-` and blanks carry on; anything else is decided one at a time.
_LEXER_JSX_TAG_STOP = re.compile(r"[^A-Za-z0-9_$\s=.:\-]")
# The files that may hold JSX. A .ts, .mts or .cts file holds none (`<T,>(x) => x`, `a < b > c` are TypeScript);
# in plain JavaScript a `<` where an expression starts can only open JSX.
_JSX_SUFFIXES = frozenset({".js", ".jsx", ".tsx"})
_LEXER_TEMPLATE_STOP = re.compile(r"[\\`$]")
_LEXER_SHELL_DOUBLE_STOP = re.compile(r'[\\"$`]')
_LEXER_REGEX_STOP = re.compile(r"[\\\r\n\[\]/]")
_LEXER_BLOCK_COMMENT_STOP = re.compile(r"[/*\n]")
_LEXER_STRING_STOPS: dict[tuple[str, str], "re.Pattern[str]"] = {}


def _lexer_string_stop(kind: str, delimiter: str) -> "re.Pattern[str]":
    key = (kind, delimiter[:1])
    pattern = _LEXER_STRING_STOPS.get(key)
    if pattern is None:
        braces = "{}" if kind == "f-string-text" else ""
        pattern = re.compile("[\\\\\n" + re.escape(delimiter[:1]) + braces + "]")
        _LEXER_STRING_STOPS[key] = pattern
    return pattern


def _lexical_positions(
    line: str,
    path_suffix: str = "",
) -> tuple[bytes, bytes]:
    """Return compact executable-code and line-comment masks for source text (`_lexical_positions_and_unresolved`
    without the unresolved slashes)."""
    executable, comments, _ = _lexical_positions_and_unresolved(line, path_suffix)
    return executable, comments


def _lexical_positions_and_unresolved(
    line: str,
    path_suffix: str = "",
) -> tuple[bytes, bytes, tuple[int, ...]]:
    """Return compact executable-code and line-comment masks for source text, and the offsets of each JavaScript
    slash the lexer could not tell a regex literal from a division (read as a division, but unresolved), and of each
    `<` in a JSX file it could not tell a JSX tag from a comparison (read as a comparison, but unresolved).

    The network detector intentionally accepts URLs in string arguments to real
    clients (for example, ``fetch("https://...")``), so stripping every string
    would hide the URL it needs to inspect.  The *client verb*, however, must be
    executable code.  Ignoring verbs quoted as fixture/output text keeps a line
    such as ``expect(html).toContain("curl https://...")`` from looking like a
    network call while preserving the real ``fetch(...)`` case.

    Interpolated strings need one extra distinction: JavaScript backtick,
    Python f-string, and Swift string text is inert, while ``${...}``, ``{...}``,
    and ``\\(...)`` replacement fields are executable code. Shell double quotes
    also preserve executable ``$(...)`` and backtick substitutions. This
    remains a conservative lexer, not a full language parser.
    """
    executable = bytearray(len(line))
    comments = bytearray(len(line))
    unresolved: list[int] = []
    # Contexts are (kind, nesting, closing_delimiter). Interpolation contexts
    # use nesting as their delimiter depth; Swift raw string text stores its
    # opening hash count there. Nested quote/template contexts sit above them.
    contexts: list[tuple[str, int, str]] = [("code", 0, "")]
    is_shell = path_suffix == ".sh"
    # Only a .js, .jsx or .tsx file holds JSX: in a .ts file `<T,>(x) => x / 2` and `a < b > c` are generics and
    # comparisons.
    is_jsx = path_suffix in _JSX_SUFFIXES
    code_stop = _LEXER_JSX_CODE_STOP if is_jsx else _LEXER_CODE_STOP
    expression_stop = _LEXER_JSX_EXPRESSION_STOP if is_jsx else _LEXER_EXPRESSION_STOP
    index = 0
    length = len(line)
    hashbang = (0, 0)
    if path_suffix in _JAVASCRIPT_SUFFIXES:
        # A `#!` line at the very start (after a byte order mark) is ECMAScript's hashbang comment: trivia the parser
        # lists as no comment. It is read as blanks (a `/` or `/*` in it opens nothing, and the first token after it
        # starts the file), then left unmarked: neither code nor a comment.
        start = 1 if line.startswith("\ufeff") else 0
        if line.startswith("#!", start):
            line_end = _JAVASCRIPT_LINE_TERMINATOR.search(line, start)
            hashbang = (start, line_end.start() if line_end else length)
            line = line[: hashbang[0]] + " " * (hashbang[1] - hashbang[0]) + line[hashbang[1] :]
    while index < length:
        kind, brace_depth, delimiter = contexts[-1]
        if kind == "code":
            stop = code_stop.search(line, index)
        elif kind == "jsx-children-text":
            stop = _LEXER_JSX_CHILDREN_STOP.search(line, index)
        elif kind == "jsx-tag":
            stop = _LEXER_JSX_TAG_STOP.search(line, index)
        elif kind in ("string-text", "f-string-text"):
            stop = _lexer_string_stop(kind, delimiter).search(line, index)
        elif kind == "template-text":
            stop = _LEXER_TEMPLATE_STOP.search(line, index)
        elif kind == "shell-double-text":
            stop = _LEXER_SHELL_DOUBLE_STOP.search(line, index)
        elif kind == "regex-text":
            stop = _LEXER_REGEX_STOP.search(line, index)
        elif kind == "block-comment":
            stop = _LEXER_BLOCK_COMMENT_STOP.search(line, index)
        else:
            stop = expression_stop.search(line, index)
        run_end = stop.start() if stop else length
        if run_end > index:
            if kind == "block-comment":
                comments[index:run_end] = b"\x01" * (run_end - index)
            elif not kind.endswith("-text"):
                executable[index:run_end] = b"\x01" * (run_end - index)
            index = run_end
            continue
        character = line[index]

        if kind == "jsx-children-text":
            # A JSX element's children: text (a `//`, `/*` or quote in it is text), `{ }` holes of code, nested
            # elements, and the closing tag (`</name>` or `</>`), after which the element is a complete expression.
            if character == "{":
                executable[index] = True
                contexts.append(("jsx-expression", 1, ""))
                index += 1
            elif line.startswith("</", index):
                close = line.find(">", index)
                close = length - 1 if close == -1 else close
                executable[index:close] = b"\x01" * (close - index)
                # The closing `>` is no operator: like a string's end, a slash after it divides.
                contexts.pop()
                index = close + 1
            elif (tag_opens := _javascript_jsx_tag_opens_at(line, index, path_suffix)) is not False:
                # Undecided, it is read as a tag (in children a `<` can only open one), but unresolved.
                if tag_opens is None:
                    unresolved.append(index)
                executable[index] = True
                contexts.append(("jsx-tag", 0, ""))
                index += 1
            else:
                index += 1
            continue

        if kind == "jsx-tag":
            # Inside `<Name ...`, up to its `>` (its children follow) or `/>` (it is complete). A comment may sit
            # between the name and attributes (`<a /*doc*/ b="1">`, `<a // c` and a new line), and any ECMAScript
            # blank (U+FEFF too) separates them.
            if line.startswith("/*", index):
                comments[index : index + 2] = b"\x01\x01"
                contexts.append(("block-comment", 1, ""))
                index += 2
            elif line.startswith("//", index):
                line_end = _JAVASCRIPT_LINE_TERMINATOR.search(line, index + 2)
                comment_end = line_end.start() if line_end else length
                comments[index:comment_end] = b"\x01" * (comment_end - index)
                index = comment_end
            elif _javascript_is_blank(character):
                executable[index] = True
                index += 1
            elif line.startswith("/>", index):
                contexts.pop()
                index += 2
            elif character == ">":
                contexts[-1] = ("jsx-children-text", 0, "")
                index += 1
            elif character in ("'", '"'):
                contexts.append(("string-text", 0, character))
                index += 1
            elif character == "{":
                executable[index] = True
                contexts.append(("jsx-expression", 1, ""))
                index += 1
            elif _javascript_identifier_character(character):
                executable[index] = True
                index += 1
            else:
                # Not a JSX tag after all (`<T,>(x) => x`): the rest is read as code.
                contexts.pop()
            continue

        if kind == "block-comment":
            if path_suffix == ".swift" and line.startswith("/*", index):
                comments[index : index + 2] = b"\x01\x01"
                contexts[-1] = (kind, brace_depth + 1, delimiter)
                index += 2
                continue
            if line.startswith("*/", index):
                comments[index : index + 2] = b"\x01\x01"
                if brace_depth == 1:
                    contexts.pop()
                else:
                    contexts[-1] = (kind, brace_depth - 1, delimiter)
                index += 2
                continue
            if character != "\n":
                comments[index] = True
            index += 1
            continue

        if kind == "string-text":
            swift_interpolation = (
                "\\" + ("#" * brace_depth) + "("
                if path_suffix == ".swift"
                else ""
            )
            if swift_interpolation and line.startswith(
                swift_interpolation,
                index,
            ):
                interpolation_end = index + len(swift_interpolation)
                executable[index:interpolation_end] = (
                    b"\x01" * len(swift_interpolation)
                )
                contexts.append(("swift-string-expression", 1, ""))
                index = interpolation_end
                continue
            if character == "\\":
                index += 1 if path_suffix == ".swift" and brace_depth else 2
                continue
            if line.startswith(delimiter, index):
                contexts.pop()
                index += len(delimiter)
                continue
            if character == "\n" and not is_shell and not delimiter.startswith(delimiter[0] * 3):
                # A one-line string never spans lines (Swift, JavaScript, Python): an unterminated one ends
                # with its line instead of hiding the rest of the file.
                contexts.pop()
                continue
            index += 1
            continue

        if kind == "regex-text":
            if character == "\\":
                index += 2
                continue
            if character in "\r\n":
                contexts.pop()
                executable[index] = True
                index += 1
                continue
            if character == "[" and brace_depth == 0:
                contexts[-1] = (kind, 1, delimiter)
            elif character == "]" and brace_depth == 1:
                contexts[-1] = (kind, 0, delimiter)
            elif character == "/" and brace_depth == 0:
                contexts.pop()
                index += 1
                while index < len(line) and line[index] in "dgimsuvy":
                    index += 1
                continue
            index += 1
            continue

        if kind == "shell-double-text":
            if character == "\\":
                index += 2
                continue
            if character == '"':
                contexts.pop()
                index += 1
                continue
            if character == "$" and index + 1 < len(line) and line[index + 1] == "(":
                executable[index] = True
                executable[index + 1] = True
                contexts.append(("shell-command-substitution", 1, ""))
                index += 2
                continue
            if character == "`":
                executable[index] = True
                contexts.append(("shell-backtick-substitution", 0, "`"))
                index += 1
                continue
            index += 1
            continue

        if kind == "f-string-text":
            # A backslash escapes the next character, but never a brace: `rf"\{{?{name}"` is a backslash, a
            # literal `{`, then the `{name}` field (cmux test_ci_cmux_next_compile_status.py's host-name regex).
            if character == "\\" and line[index + 1:index + 2] not in ("{", "}"):
                index += 2
                continue
            if line.startswith(delimiter, index):
                contexts.pop()
                index += len(delimiter)
                continue
            if character == "\n" and not delimiter.startswith(delimiter[0] * 3):
                contexts.pop()
                continue
            if character == "{" and index + 1 < len(line) and line[index + 1] == "{":
                index += 2
                continue
            if character == "}" and index + 1 < len(line) and line[index + 1] == "}":
                index += 2
                continue
            if character == "{":
                contexts.append(("f-string-expression", 1, ""))
            index += 1
            continue

        if kind == "template-text":
            if character == "\\":
                index += 2
                continue
            if character == "`":
                contexts.pop()
                index += 1
                continue
            if character == "$" and index + 1 < len(line) and line[index + 1] == "{":
                contexts.append(("template-expression", 1, ""))
                index += 2
                continue
            index += 1
            continue

        if kind == "shell-backtick-substitution" and character == "`":
            executable[index] = True
            contexts.pop()
            index += 1
            continue

        if (
            path_suffix in _C_STYLE_BLOCK_COMMENT_SUFFIXES
            and line.startswith("/*", index)
        ):
            comments[index : index + 2] = b"\x01\x01"
            contexts.append(("block-comment", 1, ""))
            index += 2
            continue

        comment_marker_length = _line_comment_marker_length(
            line,
            index,
            path_suffix,
        )
        if comment_marker_length:
            comment_end = line.find("\n", index + comment_marker_length)
            if comment_end == -1:
                comment_end = len(line)
            comments[index:comment_end] = b"\x01" * (comment_end - index)
            index = comment_end
            continue

        if is_jsx and character == "<" and (tag_opens := _javascript_jsx_tag_opens_at(line, index, path_suffix)) is not False:
            # Where an expression starts, `<Name` or `<>` opens a JSX element; after a name or a value it is a
            # comparison. Where the text cannot tell (after a `)` or `}` it cannot classify, or a slash in the
            # type-parameter lookahead it cannot), it is unresolved.
            expression_starts = _javascript_regex_literal_starts_at(line, index, executable, comments)
            if expression_starts is None or (tag_opens is None and expression_starts):
                unresolved.append(index)
            elif expression_starts:
                executable[index] = True
                contexts.append(("jsx-tag", 0, ""))
                index += 1
                continue

        if path_suffix in _JAVASCRIPT_SUFFIXES and character == "/":
            starts_regex = _javascript_regex_literal_starts_at(
                line,
                index,
                executable,
                comments,
            )
            if starts_regex is None:
                unresolved.append(index)
            elif starts_regex:
                contexts.append(("regex-text", 0, "/"))
                index += 1
                continue

        executable[index] = True
        if character == "\\" and index + 1 < len(line):
            # Outside a literal, shell uses a backslash to quote the next
            # character (notably the close/escaped/reopen idiom: '\\''), and
            # every scanned language uses backslash-newline continuation. The
            # escaped character is data, not a delimiter or grouping token.
            index += 2
            continue
        if is_shell and character == "$" and index + 1 < len(line) and line[index + 1] == "(":
            executable[index + 1] = True
            contexts.append(("shell-command-substitution", 1, ""))
            index += 2
            continue
        if (
            character in ("'", '"')
            and path_suffix in _JAVASCRIPT_SUFFIXES
            and index > 0
            and line[index - 1].isascii()
            and (line[index - 1].isalnum() or line[index - 1] in "_$")
        ):
            # No JavaScript string starts right after a word character: this is JSX text (`<p>Don't</p>`).
            index += 1
            continue
        if character in ("'", '"'):
            opening_delimiter = (
                character
                if is_shell
                else _quote_delimiter_at(line, index)
            )
            swift_raw_hashes = 0
            if path_suffix == ".swift":
                hash_index = index
                while hash_index > 0 and line[hash_index - 1] == "#":
                    hash_index -= 1
                swift_raw_hashes = index - hash_index
            closing_delimiter = (
                opening_delimiter + ("#" * swift_raw_hashes)
            )
            opening_start = index - swift_raw_hashes
            opening_end = min(
                index + len(opening_delimiter),
                len(line),
            )
            for delimiter_index in range(opening_start, opening_end):
                executable[delimiter_index] = False
            string_kind = (
                "shell-double-text"
                if is_shell and character == '"'
                else (
                    "f-string-text"
                    if _python_f_string_starts_at(line, index)
                    else "string-text"
                )
            )
            contexts.append(
                (string_kind, swift_raw_hashes, closing_delimiter)
            )
            index += len(opening_delimiter)
            continue
        if character == "`":
            if is_shell:
                contexts.append(("shell-backtick-substitution", 0, "`"))
            else:
                executable[index] = False
                contexts.append(("template-text", 0, "`"))
        elif kind in (
            "shell-command-substitution",
            "swift-string-expression",
        ) and character == "(":
            contexts[-1] = (kind, brace_depth + 1, delimiter)
        elif kind in (
            "shell-command-substitution",
            "swift-string-expression",
        ) and character == ")":
            if brace_depth == 1:
                contexts.pop()
            else:
                contexts[-1] = (kind, brace_depth - 1, delimiter)
        elif kind == "jsx-expression" and character == "{":
            contexts[-1] = (kind, brace_depth + 1, delimiter)
        elif kind == "jsx-expression" and character == "}":
            # A JSX hole's `{` and `}` are both code, so a brace count over the executable code stays balanced.
            if brace_depth == 1:
                contexts.pop()
            else:
                contexts[-1] = (kind, brace_depth - 1, delimiter)
        elif kind in ("template-expression", "f-string-expression") and character == "{":
            contexts[-1] = (kind, brace_depth + 1, delimiter)
        elif kind in ("template-expression", "f-string-expression") and character == "}":
            if brace_depth == 1:
                # The `}` that ends `${...}` or `{...}` belongs to the literal, as its `${` or `{` does: a
                # brace count over the executable code stays balanced.
                executable[index] = False
                contexts.pop()
            else:
                contexts[-1] = (kind, brace_depth - 1, delimiter)
        index += 1

    executable[hashbang[0] : hashbang[1]] = bytes(hashbang[1] - hashbang[0])
    return bytes(executable), bytes(comments), tuple(unresolved)


@lru_cache(maxsize=128)
def _cached_lexical_positions(
    line: str,
    path_suffix: str,
) -> tuple[bytes, bytes]:
    return _lexical_positions(line, path_suffix)


def _source_lexical_positions(
    line: str,
    path_suffix: str = "",
) -> tuple[bytes, bytes]:
    if len(line) > _LEXER_CACHE_SOURCE_LIMIT:
        return _lexical_positions(line, path_suffix)
    return _cached_lexical_positions(line, path_suffix)


def _executable_code_positions(
    line: str,
    path_suffix: str = "",
) -> bytes:
    return _source_lexical_positions(line, path_suffix)[0]


def _strip_comments(source: str, path_suffix: str) -> str:
    comments = _source_lexical_positions(source, path_suffix)[1]
    if not any(comments):
        return source
    return "".join(
        " " if comments[index] else character
        for index, character in enumerate(source)
    )


def _is_inside_string_literal(
    line: str,
    offset: int,
    path_suffix: str = "",
) -> bool:
    positions = _executable_code_positions(line, path_suffix)
    return 0 <= offset < len(positions) and not positions[offset]


_CODE_MARK = re.compile(r"[{};]")


@dataclass(frozen=True)
class _MaskedLine:
    """One line of a source (`str.splitlines`) as the lexer sees it.

    `masked` is the line with comments blanked and each literal's text (a string, a template, a regex literal)
    blanked between its first and last character, so positions line up with the line and a quote still marks
    where a literal starts. `marks` are the `{`, `}` and `;` of executable code, by column. `in_literal`: the
    line starts inside a string or block comment that an earlier line opened (its indentation is text).
    """

    text: str
    masked: str
    marks: tuple[tuple[int, str], ...]
    in_literal: bool = False


_LEXER_LITERAL_RUN = re.compile(r"\x00+")
_LEXER_COMMENT_RUN = re.compile(r"\x02+")
_LINE_TEXT = re.compile(r"[^\r\n]")


def _masked_lines(text: str, path_suffix: str, *, with_masked: bool = True) -> list[_MaskedLine]:
    """TEXT's lines with strings, templates, regex literals and comments masked by the one lexer.

    The lexer runs over the whole text, so a multi-line string (Swift `\"\"\"`, a JavaScript template, a Python
    triple-quoted string) or block comment masks every line it spans. Without WITH_MASKED each line's `masked`
    is its text (for a caller that reads only the marks).
    """
    executable, comments, _ = _whole_text_positions(text, path_suffix)
    masked = text
    if with_masked:
        # One character per position: 1 code, 2 comment, 0 literal text (a string, template or regex literal).
        kinds = bytes(code | (comment << 1) for code, comment in zip(executable, comments)).decode("latin-1")
        characters = list(text)
        for run in _LEXER_COMMENT_RUN.finditer(kinds):
            characters[run.start():run.end()] = " " * (run.end() - run.start())
        for run in _LEXER_LITERAL_RUN.finditer(kinds):
            # Keep a literal's first and last character (its quotes); blank what is between, but its line breaks.
            inner_start, inner_end = run.start() + 1, run.end() - 1
            if inner_end > inner_start:
                characters[inner_start:inner_end] = _LINE_TEXT.sub(" ", text[inner_start:inner_end])
        masked = "".join(characters)
    lines: list[_MaskedLine] = []
    offset = 0
    for line in text.splitlines(keepends=True):
        stripped = line.rstrip("\r\n\x0b\x0c\x1c\x1d\x1e\x85\u2028\u2029")
        end = offset + len(stripped)
        marks = tuple(
            (match.start() - offset, match.group())
            for match in _CODE_MARK.finditer(text, offset, end)
            if executable[match.start()]
        )
        lines.append(
            _MaskedLine(
                stripped,
                masked[offset:end],
                marks,
                offset > 0 and not executable[offset - 1] and not comments[offset - 1],
            )
        )
        offset += len(line)
    return lines


def _call_end(
    line: str,
    opening_paren: int,
    path_suffix: str = "",
) -> int:
    """Return the closing parenthesis offset, or the physical line end."""
    depth = 0
    executable = _executable_code_positions(line, path_suffix)
    for index in range(opening_paren, len(line)):
        if not executable[index]:
            continue
        character = line[index]
        if character == "(":
            depth += 1
        elif character == ")":
            depth -= 1
            if depth == 0:
                return index
    return len(line)


def _quoted_argument_bounds(
    line: str,
    argument_start: int,
) -> Optional[tuple[int, int]]:
    """Return content bounds for the first quoted positional or keyword argument."""
    index = argument_start
    while index < len(line) and line[index].isspace():
        index += 1

    keyword = re.match(r"[A-Za-z_][A-Za-z0-9_]*\s*=\s*", line[index:])
    if keyword:
        index += len(keyword.group(0))

    # Python string prefixes may precede a shell command string.
    prefix = re.match(r"(?i)(?:[rubf]{1,2})?(?=['\"`])", line[index:])
    if prefix:
        index += len(prefix.group(0))
    if index >= len(line) or line[index] not in ("'", '"', "`"):
        return None

    delimiter = "`" if line[index] == "`" else _quote_delimiter_at(line, index)
    content_start = index + len(delimiter)
    index = content_start
    while index < len(line):
        if line[index] == "\\":
            index += 2
            continue
        if line.startswith(delimiter, index):
            return content_start, index
        index += 1
    return content_start, len(line)


def _trim_bounds(line: str, start: int, end: int) -> tuple[int, int]:
    while start < end and line[start].isspace():
        start += 1
    while end > start and line[end - 1].isspace():
        end -= 1
    return start, end


_ARGUMENT_LABEL = re.compile(
    r"""(?x)
    (?:
        (?P<bare>[A-Za-z_][A-Za-z0-9_]*)\s*(?:=|:)
      | (?P<quote>["'])(?P<quoted>[A-Za-z_][A-Za-z0-9_]*)(?P=quote)\s*:
      | \[\s*(?P<computed_quote>["'`])
        (?P<computed>[A-Za-z_][A-Za-z0-9_]*)
        (?P=computed_quote)\s*\]\s*:
    )
    \s*
    """
)


def _parse_call_argument(
    line: str,
    bounds: tuple[int, int],
) -> _CallArgument:
    start, end = bounds
    label_match = _ARGUMENT_LABEL.match(line[start:end])
    label = (
        next(
            (
                label_match.group(group)
                for group in ("bare", "quoted", "computed")
                if label_match.group(group) is not None
            ),
            None,
        )
        if label_match
        else None
    )
    if label_match:
        start += len(label_match.group(0))
    return _CallArgument(
        value_bounds=_trim_bounds(line, start, end),
        label=label,
    )


def _arguments_in_range(
    line: str,
    start: int,
    end: int,
    path_suffix: str = "",
) -> list[_CallArgument]:
    """Return comma-delimited arguments without splitting nested expressions."""
    executable = _executable_code_positions(line, path_suffix)
    arguments: list[_CallArgument] = []
    argument_start = start
    paren_depth = 0
    bracket_depth = 0
    brace_depth = 0

    for index in range(argument_start, end):
        if not executable[index]:
            continue
        character = line[index]
        if character == "(":
            paren_depth += 1
        elif character == ")":
            paren_depth = max(0, paren_depth - 1)
        elif character == "[":
            bracket_depth += 1
        elif character == "]":
            bracket_depth = max(0, bracket_depth - 1)
        elif character == "{":
            brace_depth += 1
        elif character == "}":
            brace_depth = max(0, brace_depth - 1)
        elif character == "," and not (paren_depth or bracket_depth or brace_depth):
            bounds = _trim_bounds(line, argument_start, index)
            if bounds[0] < bounds[1]:
                arguments.append(_parse_call_argument(line, bounds))
            argument_start = index + 1

    bounds = _trim_bounds(line, argument_start, end)
    if bounds[0] < bounds[1]:
        arguments.append(_parse_call_argument(line, bounds))
    return arguments


def _call_arguments(
    line: str,
    opening_paren: int,
    path_suffix: str = "",
) -> list[_CallArgument]:
    """Return top-level call arguments without splitting nested expressions."""
    return _arguments_in_range(
        line,
        opening_paren + 1,
        _call_end(line, opening_paren, path_suffix),
        path_suffix,
    )


def _object_properties(
    line: str,
    bounds: tuple[int, int],
    path_suffix: str = "",
) -> list[_CallArgument]:
    """Return the top-level properties of an object literal argument."""
    start, end = _trim_bounds(line, *bounds)
    if end - start < 2 or line[start] != "{" or line[end - 1] != "}":
        return []
    return _arguments_in_range(line, start + 1, end - 1, path_suffix)


def _select_labeled_argument(
    arguments: list[_CallArgument],
    labels: frozenset[str],
) -> Optional[_CallArgument]:
    return next(
        (
            argument
            for argument in arguments
            if argument.label is not None
            and argument.label.lower() in labels
        ),
        None,
    )


def _select_call_argument(
    arguments: list[_CallArgument],
    labels: frozenset[str],
    positional_index: int,
) -> Optional[_CallArgument]:
    if labeled := _select_labeled_argument(arguments, labels):
        return labeled

    positional_arguments = [
        argument
        for argument in arguments
        if argument.label is None
    ]
    if positional_index >= len(positional_arguments):
        return None
    return positional_arguments[positional_index]


def _argv_source_ranges(
    line: str,
    opening_paren: int,
    path_suffix: str = "",
    object_command_labels: frozenset[str] = _NO_ARGUMENT_LABELS,
) -> list[tuple[int, int]]:
    """Return only command/argv inputs, excluding later launcher options."""
    arguments = _call_arguments(line, opening_paren, path_suffix)
    if not arguments:
        return []

    command_argument = _select_call_argument(
        arguments,
        _ARGV_COMMAND_LABELS,
        positional_index=0,
    )
    if command_argument is None:
        return []

    first = command_argument.value_bounds
    if object_command_labels and line[first[0] : first[0] + 1] == "{":
        object_command = _select_labeled_argument(
            _object_properties(line, first, path_suffix),
            object_command_labels,
        )
        return [object_command.value_bounds] if object_command is not None else []

    ranges = [first]
    if (
        command_argument.label is not None
        or line[first[0] : first[0] + 1] in ("(", "[")
    ):
        return ranges

    positional_arguments = [
        argument
        for argument in arguments
        if argument.label is None
    ]
    if len(positional_arguments) > 1:
        second = positional_arguments[1].value_bounds
        if line[second[0] : second[0] + 1] in ("(", "["):
            ranges.append(second)
    return ranges


def _argv_element(
    line: str,
    bounds: tuple[int, int],
) -> _ArgvElement:
    """Return an argv element while retaining dynamic positional slots."""
    start, end = _trim_bounds(line, *bounds)
    prefix = re.match(r"(?i)(?:[rubf]{1,2})?(?=['\"`])", line[start:end])
    quote_start = start + len(prefix.group(0)) if prefix else start
    if quote_start >= end or line[quote_start] not in ("'", '"', "`"):
        return _ArgvElement((start, end), None)

    delimiter = (
        "`"
        if line[quote_start] == "`"
        else _quote_delimiter_at(line, quote_start)
    )
    literal_bounds = _quoted_argument_bounds(line, start)
    if (
        literal_bounds is None
        or literal_bounds[1] + len(delimiter) != end
    ):
        return _ArgvElement((start, end), None)
    return _ArgvElement(
        literal_bounds,
        line[literal_bounds[0] : literal_bounds[1]],
    )


def _argv_range_elements(
    line: str,
    bounds: tuple[int, int],
    path_suffix: str,
) -> list[_ArgvElement]:
    """Split one command source range into top-level argv elements."""
    start, end = _trim_bounds(line, *bounds)
    if start >= end or line[start] not in ("(", "["):
        return [_argv_element(line, (start, end))]

    opening = line[start]
    closing = ")" if opening == "(" else "]"
    executable = _executable_code_positions(line, path_suffix)
    depth = 0
    container_end: Optional[int] = None
    for index in range(start, end):
        if not executable[index]:
            continue
        if line[index] == opening:
            depth += 1
        elif line[index] == closing:
            depth -= 1
            if depth == 0:
                container_end = index
                break
    if container_end is None:
        return []

    return [
        _argv_element(line, argument.value_bounds)
        for argument in _arguments_in_range(
            line,
            start + 1,
            container_end,
            path_suffix,
        )
    ]


def _argv_elements(
    line: str,
    opening_paren: int,
    path_suffix: str = "",
    object_command_labels: frozenset[str] = _NO_ARGUMENT_LABELS,
) -> list[_ArgvElement]:
    """Return positional argv elements when argv[0] is a quoted literal."""
    ranges = _argv_source_ranges(
        line,
        opening_paren,
        path_suffix,
        object_command_labels,
    )
    if not ranges:
        return []

    elements = [
        element
        for source_range in ranges
        for element in _argv_range_elements(
            line,
            source_range,
            path_suffix,
        )
    ]
    if not elements or elements[0].literal is None:
        return []
    return elements


_SHELL_ASSIGNMENT_WORD = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
_SHELL_REDIRECTION_PREFIX = re.compile(
    r"^(?:\d+|\{[A-Za-z_][A-Za-z0-9_]*\})?"
    r"(?:<<<|<<-|<<|<>|&>>|&>|>>|>\||<&|>&|<|>)"
)
_COMMAND_WRAPPER_SPECS = {
    "builtin": _CommandWrapperSpec(frozenset()),
    "command": _CommandWrapperSpec(frozenset()),
    "env": _CommandWrapperSpec(
        frozenset({"-C", "--chdir", "-S", "--split-string", "-u", "--unset"}),
        allows_assignments=True,
    ),
    "exec": _CommandWrapperSpec(frozenset()),
    "gtimeout": _CommandWrapperSpec(
        frozenset({"-k", "--kill-after", "-s", "--signal"}),
        leading_operands=1,
    ),
    "nice": _CommandWrapperSpec(
        frozenset({"-n", "--adjustment"}),
    ),
    "nohup": _CommandWrapperSpec(frozenset()),
    "sudo": _CommandWrapperSpec(
        frozenset(
            {
                "-C",
                "--close-from",
                "-D",
                "--chdir",
                "-R",
                "--chroot",
                "-T",
                "--command-timeout",
                "-U",
                "--other-user",
                "-a",
                "--auth-type",
                "-c",
                "--login-class",
                "-g",
                "--group",
                "-h",
                "--host",
                "-p",
                "--prompt",
                "-r",
                "--role",
                "-t",
                "--type",
                "-u",
                "--user",
            }
        ),
        allows_assignments=True,
    ),
    "time": _CommandWrapperSpec(
        frozenset({"-f", "--format", "-o", "--output"}),
    ),
    "timeout": _CommandWrapperSpec(
        frozenset({"-k", "--kill-after", "-s", "--signal"}),
        leading_operands=1,
    ),
}
_SHELL_CONTROL_FLOW_PREFIXES = frozenset(
    {"!", "do", "elif", "else", "if", "then", "until", "while", "{"}
)


def _is_shell_command_separator(
    line: str,
    index: int,
    executable: bytes,
) -> bool:
    """Return whether an executable shell metacharacter splits commands."""
    character = line[index]
    if character not in ";|&\n":
        return False
    if character in ";\n":
        return True

    previous = line[index - 1] if index > 0 and executable[index - 1] else ""
    following = (
        line[index + 1]
        if index + 1 < len(line) and executable[index + 1]
        else ""
    )
    if character == "&" and (previous in "<>" or following == ">"):
        return False
    return not (character == "|" and previous == ">")


def _shell_command_region_bounds(
    line: str,
    offset: int,
) -> tuple[int, int]:
    """Return the shell command region containing an executable offset."""
    executable = _executable_code_positions(line, ".sh")
    contexts: list[str] = []
    starts = [0]

    for index in range(min(offset, len(line))):
        if not executable[index]:
            continue
        character = line[index]
        if character == "(":
            contexts.append("paren")
            starts.append(index + 1)
        elif character == ")":
            if contexts and contexts[-1] == "paren":
                contexts.pop()
                starts.pop()
            else:
                # An unmatched close parenthesis terminates a shell case arm's
                # pattern. The command list begins immediately after it.
                starts[-1] = index + 1
        elif character == "`":
            if contexts and contexts[-1] == "backtick":
                contexts.pop()
                starts.pop()
            else:
                contexts.append("backtick")
                starts.append(index + 1)
        elif _is_shell_command_separator(line, index, executable):
            starts[-1] = index + 1

    start = starts[-1]
    base_depth = len(contexts)
    for index in range(offset, len(line)):
        if not executable[index]:
            continue
        character = line[index]
        if character == "(":
            contexts.append("paren")
        elif character == ")":
            if len(contexts) == base_depth and contexts[-1:] == ["paren"]:
                return start, index
            if contexts and contexts[-1] == "paren":
                contexts.pop()
        elif character == "`":
            if contexts and contexts[-1] == "backtick":
                if len(contexts) == base_depth:
                    return start, index
                contexts.pop()
            else:
                contexts.append("backtick")
        elif (
            _is_shell_command_separator(line, index, executable)
            and len(contexts) == base_depth
        ):
            return start, index
    return start, len(line)


def _shell_redirection_next_index(
    line: str,
    words: list[tuple[int, int]],
    index: int,
) -> Optional[int]:
    """Return the word after a shell redirection and its optional operand."""
    start, end = words[index]
    raw = line[start:end]
    match = _SHELL_REDIRECTION_PREFIX.match(raw)
    if match is None:
        return None

    executable = _executable_code_positions(line, ".sh")
    if not all(executable[start + offset] for offset in range(match.end())):
        return None
    if match.end() < len(raw):
        return index + 1
    return min(len(words), index + 2)


def _shell_next_non_redirection_index(
    line: str,
    words: list[tuple[int, int]],
    index: int,
) -> int:
    while index < len(words):
        next_index = _shell_redirection_next_index(
            line,
            words,
            index,
        )
        if next_index is None:
            break
        index = next_index
    return index


def _command_wrapper_nested_index(
    arguments: list[Optional[str]],
    wrapper_index: int,
    spec: _CommandWrapperSpec,
) -> Optional[int]:
    """Return the nested command index after a wrapper's own arguments."""
    index = wrapper_index + 1
    while index < len(arguments):
        argument = arguments[index]
        if argument is None:
            return None
        if argument == "--":
            index += 1
            break

        flag, separator, _ = argument.partition("=")
        if flag in spec.options_with_values:
            index += 1
            if not separator and index < len(arguments):
                index += 1
            continue
        if argument.startswith("-"):
            index += 1
            continue
        break

    operands_remaining = spec.leading_operands
    while operands_remaining and index < len(arguments):
        index += 1
        operands_remaining -= 1

    if spec.allows_assignments:
        while index < len(arguments):
            argument = arguments[index]
            if argument is None:
                return None
            if not _SHELL_ASSIGNMENT_WORD.match(argument):
                break
            index += 1
    return index


def _command_executable_index(
    arguments: list[Optional[str]],
    start_index: int = 0,
) -> Optional[int]:
    """Resolve nested command wrappers to the executable token."""
    index = start_index
    while index < len(arguments):
        command = arguments[index]
        if command is None:
            return None
        command_name = command.rsplit("/", 1)[-1]
        spec = _COMMAND_WRAPPER_SPECS.get(command_name)
        if spec is None:
            return index
        index = _command_wrapper_nested_index(
            arguments,
            index,
            spec,
        )
        if index is None:
            return None
    return None


def _shell_command_word_bounds(
    line: str,
    offset: int,
) -> Optional[tuple[int, int]]:
    """Return the shell word that owns command position around an offset."""
    start, end = _shell_command_region_bounds(line, offset)
    words = _shell_word_bounds(line, start, end)
    index = 0
    while index < len(words):
        if index == 0:
            if (body_start := _shell_function_prefix_end(line, words)) is not None:
                index = body_start
                continue
        if (next_index := _shell_redirection_next_index(line, words, index)) is not None:
            index = next_index
            continue
        raw = line[words[index][0] : words[index][1]]
        is_unquoted = raw[:1] not in ("'", '"')
        if is_unquoted and _SHELL_ASSIGNMENT_WORD.match(raw):
            index += 1
            continue
        command, _ = _shell_word_value_and_bounds(line, words[index])
        command_name = command.rsplit("/", 1)[-1]
        if is_unquoted and command_name in _SHELL_CONTROL_FLOW_PREFIXES:
            index += 1
            continue
        if command_name in _COMMAND_WRAPPER_SPECS:
            wrapper_words: list[tuple[int, int]] = []
            wrapper_index = index
            while wrapper_index < len(words):
                wrapper_index = _shell_next_non_redirection_index(
                    line,
                    words,
                    wrapper_index,
                )
                if wrapper_index >= len(words):
                    break
                wrapper_words.append(words[wrapper_index])
                wrapper_index += 1
            wrapper_arguments = [
                _shell_word_value_and_bounds(line, word)[0]
                for word in wrapper_words
            ]
            executable_index = _command_executable_index(
                wrapper_arguments,
            )
            return (
                wrapper_words[executable_index]
                if executable_index is not None
                else None
            )
        return words[index]
    return None


def _shell_statement_end(line: str, start: int) -> int:
    executable = _executable_code_positions(line, ".sh")
    for index in range(start, len(line)):
        if executable[index] and _is_shell_command_separator(line, index, executable):
            return index
    return len(line)


def _shell_word_bounds(
    line: str,
    start: int,
    end: int,
) -> list[tuple[int, int]]:
    """Return shell words while preserving their source offsets."""
    executable = _executable_code_positions(line, ".sh")
    words: list[tuple[int, int]] = []
    index = start
    while index < end:
        while index < end:
            if executable[index] and line[index].isspace():
                index += 1
                continue
            if (
                executable[index]
                and line[index] == "\\"
                and index + 1 < end
                and line[index + 1] == "\n"
            ):
                index += 2
                continue
            break
        if index >= end or (
            executable[index]
            and _is_shell_command_separator(line, index, executable)
        ):
            break
        word_start = index
        while index < end:
            if (
                executable[index]
                and line[index] == "\\"
                and index + 1 < end
                and line[index + 1] == "\n"
            ):
                index += 2
                continue
            if executable[index] and (
                line[index].isspace()
                or _is_shell_command_separator(line, index, executable)
            ):
                break
            index += 1
        words.append((word_start, index))
    return words


def _shell_word_value_and_bounds(
    line: str,
    bounds: tuple[int, int],
) -> tuple[str, tuple[int, int]]:
    start, end = bounds
    if end - start >= 2 and line[start] in ("'", '"') and line[end - 1] == line[start]:
        start += 1
        end -= 1
    return line[start:end], (start, end)


def _shell_function_prefix_end(
    line: str,
    words: list[tuple[int, int]],
) -> Optional[int]:
    """Return the first body-command index for a shell function definition."""
    if not words:
        return None
    values = [
        _shell_word_value_and_bounds(line, word)[0]
        for word in words
    ]
    if values[0].endswith("()") and len(values) > 1 and values[1] == "{":
        return 2
    if (
        len(values) > 2
        and values[1] == "()"
        and values[2] == "{"
    ):
        return 3
    if values[0] == "function":
        index = 2
        if len(values) > 1 and values[1].endswith("()"):
            index = 2
        if len(values) > index and values[index] == "{":
            return index + 1
    if values[0] == "{":
        return 1
    return None


def _shell_env_split_source_bounds(
    line: str,
    offset: int,
) -> Optional[tuple[int, int]]:
    """Return the command range consumed by a shell-form ``env -S`` wrapper."""
    statement_start, statement_end = _shell_command_region_bounds(line, offset)
    words = _shell_word_bounds(line, statement_start, statement_end)
    index = 0
    while index < len(words):
        if (next_index := _shell_redirection_next_index(line, words, index)) is not None:
            index = next_index
            continue
        raw = line[words[index][0] : words[index][1]]
        value, _ = _shell_word_value_and_bounds(line, words[index])
        if raw[:1] not in ("'", '"') and _SHELL_ASSIGNMENT_WORD.match(raw):
            index += 1
            continue
        if value.rsplit("/", 1)[-1] != "env":
            return None
        index += 1
        break
    if index == 0 or index >= len(words):
        return None

    while index < len(words):
        value, bounds = _shell_word_value_and_bounds(line, words[index])
        if value in ("-S", "--split-string"):
            if index + 1 >= len(words):
                return None
            source_word = words[index + 1]
            _source_value, source_bounds = _shell_word_value_and_bounds(
                line,
                source_word,
            )
            source_end = (
                source_bounds[1]
                if line[source_word[0] : source_word[1]].startswith(("'", '"'))
                else statement_end
            )
            return (source_bounds[0], source_end)
        if value.startswith("-S") and len(value) > 2:
            return (bounds[0] + 2, bounds[1])
        if value.startswith("--split-string="):
            return (bounds[0] + len("--split-string="), bounds[1])
        if value in ("-C", "--chdir", "-u", "--unset"):
            index += 2
            continue
        if value.startswith("-") or _SHELL_ASSIGNMENT_WORD.match(value):
            index += 1
            continue
        return None
    return None


def _evaluated_source_argument_bounds(
    line: str,
    arguments: list[tuple[int, int]],
    spec: _InterpreterSourceSpec,
) -> Optional[tuple[int, int]]:
    index = 0
    while index < len(arguments):
        argument, argument_bounds = _shell_word_value_and_bounds(
            line,
            arguments[index],
        )
        if argument == "--":
            return None

        attached_flag = _attached_source_flag_length(argument, spec)
        if attached_flag is not None:
            source_start = argument_bounds[0] + attached_flag
            return _quoted_argument_bounds(line, source_start) or (
                source_start,
                argument_bounds[1],
            )

        flag, separator, _ = argument.partition("=")
        if spec.source_flag_pattern.fullmatch(flag):
            if separator:
                source_start = argument_bounds[0] + len(flag) + 1
                source_bounds = (source_start, argument_bounds[1])
                return _quoted_argument_bounds(line, source_start) or source_bounds
            if index + 1 >= len(arguments):
                return None
            source_start = arguments[index + 1][0]
            return _quoted_argument_bounds(line, source_start) or arguments[index + 1]

        if argument in spec.options_with_values:
            index += 2
            continue
        if argument.startswith(("-", "+")):
            index += 1
            continue
        return None
    return None


def _attached_source_flag_length(
    argument: str,
    spec: _InterpreterSourceSpec,
) -> Optional[int]:
    """Return the prefix length for an interpreter flag glued to its source."""
    if spec is _SHELL_SOURCE_SPEC:
        match = re.match(r"^-[A-Za-z]*c[A-Za-z]*(?=['\"`])", argument)
    elif spec is _PYTHON_SOURCE_SPEC:
        match = re.match(r"^-c(?=['\"`])", argument)
    else:
        match = re.match(r"^(?:-e|--eval|-p|--print)(?=['\"`])", argument)
    return len(match.group(0)) if match is not None else None


def _interpreter_source_spec(executable: str) -> Optional[_InterpreterSourceSpec]:
    executable_name = executable.rsplit("/", 1)[-1]
    return next(
        (
            spec
            for spec in _INTERPRETER_SOURCE_SPECS
            if spec.executable_pattern.fullmatch(executable_name)
        ),
        None,
    )


def _interpreter_command_source_bounds(
    line: str,
    command_end: int,
    spec: _InterpreterSourceSpec,
) -> Optional[tuple[int, int]]:
    statement_end = _shell_statement_end(line, command_end)
    words = _shell_word_bounds(line, command_end, statement_end)
    return _evaluated_source_argument_bounds(line, words, spec)


def _shell_eval_target_ranges(
    line: str,
    argument_start: int,
    verb_start: int,
) -> list[tuple[int, int]]:
    statement_end = _shell_statement_end(line, argument_start)
    arguments = _shell_word_bounds(line, argument_start, statement_end)
    source_parts: list[str] = []
    source_length = 0
    source_verb_start: Optional[int] = None

    for argument in arguments:
        value, value_bounds = _shell_word_value_and_bounds(line, argument)
        if source_parts:
            source_length += 1
        if _bounds_contain_offset(value_bounds, verb_start):
            source_verb_start = source_length + verb_start - value_bounds[0]
        source_parts.append(value)
        source_length += len(value)

    if source_verb_start is None:
        return []
    source = " ".join(source_parts)
    nested_match = next(
        (
            match
            for match in _NETWORK_VERB.finditer(source)
            if match.start() <= source_verb_start < match.end()
        ),
        None,
    )
    if nested_match is None:
        return []
    nested_targets = _network_target_ranges(source, nested_match, ".sh")
    if not any(
        _contains_public_network_url(source[start:end])
        for start, end in nested_targets
    ):
        return []
    statement_start, _ = _shell_command_region_bounds(line, verb_start)
    return [(statement_start, statement_end)]


def _call_uses_explicit_shell(
    line: str,
    opening_paren: int,
    path_suffix: str = "",
) -> bool:
    arguments = _call_arguments(line, opening_paren, path_suffix)
    candidates = list(arguments)
    if path_suffix in _JAVASCRIPT_SUFFIXES:
        for argument in arguments:
            candidates.extend(
                _object_properties(line, argument.value_bounds, path_suffix)
            )

    shell_mode = _select_labeled_argument(candidates, _SHELL_MODE_LABELS)
    if shell_mode is None:
        return False

    start, end = shell_mode.value_bounds
    raw_value = line[start:end].strip()
    if raw_value in ("True", "true"):
        return True

    # Python accepts any truthy value for ``shell``.  Keep the detector
    # conservative, but recognize numeric literals whose truthiness is known
    # without evaluating arbitrary test code (for example ``shell=1``).
    if re.fullmatch(r"[+-]?(?:[1-9]\d*|0[xX][0-9a-fA-F]+)", raw_value):
        return True

    quoted = _quoted_argument_bounds(line, start)
    return quoted is not None and quoted[0] < quoted[1] < end


def _argv_interpreter_source_context(
    line: str,
    opening_paren: int,
    path_suffix: str = "",
    object_command_labels: frozenset[str] = _NO_ARGUMENT_LABELS,
) -> Optional[tuple[tuple[int, int], _InterpreterSourceSpec]]:
    """Return a known interpreter's evaluated source range and language spec."""
    elements = _argv_elements(
        line,
        opening_paren,
        path_suffix,
        object_command_labels,
    )
    token_index = _argv_executable_index(elements)
    if token_index is None or len(elements) - token_index < 2:
        return None

    executable = elements[token_index].literal
    if executable is None:
        return None
    spec = _interpreter_source_spec(executable)
    if spec is None:
        return None
    source_bounds = _evaluated_source_argument_bounds(
        line,
        [element.value_bounds for element in elements[token_index + 1 :]],
        spec,
    )
    return (source_bounds, spec) if source_bounds is not None else None


def _argv_interpreter_source_bounds(
    line: str,
    opening_paren: int,
    path_suffix: str = "",
    object_command_labels: frozenset[str] = _NO_ARGUMENT_LABELS,
) -> Optional[tuple[int, int]]:
    """Return the argv word a known interpreter consumes as evaluated source."""
    context = _argv_interpreter_source_context(
        line,
        opening_paren,
        path_suffix,
        object_command_labels,
    )
    return context[0] if context is not None else None


def _interpreter_source_suffix(spec: _InterpreterSourceSpec) -> str:
    if spec is _SHELL_SOURCE_SPEC:
        return ".sh"
    if spec is _PYTHON_SOURCE_SPEC:
        return ".py"
    return ".ts"


def _nested_network_source_target_ranges(
    line: str,
    source_bounds: tuple[int, int],
    verb_start: int,
    path_suffix: str,
    require_public_url: bool = True,
) -> list[tuple[int, int]]:
    """Resolve a network verb inside a command string using that language's rules."""
    if not _bounds_contain_offset(source_bounds, verb_start):
        return []
    source_start, source_end = source_bounds
    source = line[source_start:source_end]
    relative_verb_start = verb_start - source_start
    nested_match = next(
        (
            nested
            for nested in _NETWORK_VERB.finditer(source)
            if nested.start() <= relative_verb_start < nested.end()
        ),
        None,
    )
    if nested_match is None:
        return []
    nested_ranges = _network_target_ranges(source, nested_match, path_suffix)
    if require_public_url and not any(
        _contains_public_network_url(source[start:end])
        for start, end in nested_ranges
    ):
        return []
    return [
        (source_start + start, source_start + end)
        for start, end in nested_ranges
    ]


def _argv_env_split_source_bounds(
    line: str,
    opening_paren: int,
    path_suffix: str,
    object_command_labels: frozenset[str],
) -> Optional[tuple[int, int]]:
    """Return the command string consumed by an argv-form ``env -S`` wrapper."""
    elements = _argv_elements(
        line,
        opening_paren,
        path_suffix,
        object_command_labels,
    )
    if not elements or elements[0].literal is None:
        return None
    if elements[0].literal.rsplit("/", 1)[-1] != "env":
        return None

    index = 1
    while index < len(elements):
        value = elements[index].literal
        if value is None:
            return None
        bounds = elements[index].value_bounds
        if value in ("-S", "--split-string"):
            return (
                elements[index + 1].value_bounds
                if index + 1 < len(elements)
                else None
            )
        if value.startswith("-S") and len(value) > 2:
            return (bounds[0] + 2, bounds[1])
        if value.startswith("--split-string="):
            return (bounds[0] + len("--split-string="), bounds[1])
        if value in ("-C", "--chdir", "-u", "--unset"):
            index += 2
            continue
        if value.startswith("-") or _SHELL_ASSIGNMENT_WORD.match(value):
            index += 1
            continue
        return None
    return None


def _argv_executable_index(
    elements: list[_ArgvElement],
) -> Optional[int]:
    if not elements:
        return None
    return _command_executable_index(
        [element.literal for element in elements]
    )


def _argv_executable_bounds(
    line: str,
    opening_paren: int,
    path_suffix: str = "",
    object_command_labels: frozenset[str] = _NO_ARGUMENT_LABELS,
) -> Optional[tuple[int, int]]:
    elements = _argv_elements(
        line,
        opening_paren,
        path_suffix,
        object_command_labels,
    )
    index = _argv_executable_index(elements)
    return elements[index].value_bounds if index is not None else None


def _bounds_contain_offset(bounds: tuple[int, int], offset: int) -> bool:
    return bounds[0] <= offset < bounds[1]


def _concatenated_literal_source(
    line: str,
    bounds: tuple[int, int],
) -> Optional[str]:
    """Reconstruct adjacent quoted literals joined by ``+`` from one argument."""
    start, end = _trim_bounds(line, *bounds)
    cursor = start
    parts: list[str] = []
    while cursor < end:
        while cursor < end and line[cursor].isspace():
            cursor += 1
        if cursor >= end:
            break
        literal = _quoted_argument_bounds(line, cursor)
        if literal is None:
            return None
        content_start, content_end = literal
        quote_start = cursor
        prefix = re.match(r"(?i)(?:[rubf]{1,2})?(?=['\"`])", line[cursor:end])
        if prefix is not None:
            quote_start += len(prefix.group(0))
        delimiter = (
            "`"
            if line[quote_start] == "`"
            else _quote_delimiter_at(line, quote_start)
        )
        parts.append(line[content_start:content_end])
        cursor = content_end + len(delimiter)
        while cursor < end and line[cursor].isspace():
            cursor += 1
        if cursor >= end:
            break
        if line[cursor] != "+":
            return None
        cursor += 1
    return "".join(parts) if parts else None


def _explicit_shell_literal_target_ranges(
    line: str,
    opening_paren: int,
    path_suffix: str,
) -> list[tuple[int, int]]:
    """Return a command argument range when explicit shell code is hardcoded."""
    if not _call_uses_explicit_shell(line, opening_paren, path_suffix):
        return []
    arguments = _call_arguments(line, opening_paren, path_suffix)
    command_argument = _select_call_argument(
        arguments,
        _ARGV_COMMAND_LABELS,
        0,
    )
    if command_argument is None:
        return []
    source = _concatenated_literal_source(line, command_argument.value_bounds)
    if source is None or not _contains_public_network_url(source):
        return []
    if _live_network_verb_offsets(source, ".sh"):
        return [command_argument.value_bounds]
    return []


def _argv_execution_target_ranges(
    line: str,
    opening_paren: int,
    verb_start: int,
    path_suffix: str,
    object_command_labels: frozenset[str] = _NO_ARGUMENT_LABELS,
) -> list[tuple[int, int]]:
    interpreter_context = _argv_interpreter_source_context(
        line,
        opening_paren,
        path_suffix,
        object_command_labels,
    )
    if interpreter_context is not None:
        evaluated_source, source_spec = interpreter_context
        if _bounds_contain_offset(evaluated_source, verb_start):
            return _nested_network_source_target_ranges(
                line,
                evaluated_source,
                verb_start,
                _interpreter_source_suffix(source_spec),
            )

    env_split_source = _argv_env_split_source_bounds(
        line,
        opening_paren,
        path_suffix,
        object_command_labels,
    )
    if env_split_source is not None:
        env_split_ranges = _nested_network_source_target_ranges(
            line,
            env_split_source,
            verb_start,
            ".sh",
        )
        if env_split_ranges:
            return env_split_ranges
        if _bounds_contain_offset(env_split_source, verb_start):
            return []

    literal_ranges = _explicit_shell_literal_target_ranges(
        line,
        opening_paren,
        path_suffix,
    )
    if literal_ranges:
        return literal_ranges

    executable_bounds = _argv_executable_bounds(
        line,
        opening_paren,
        path_suffix,
        object_command_labels,
    )
    if executable_bounds is None or not _bounds_contain_offset(
        executable_bounds,
        verb_start,
    ):
        return []

    command = line[executable_bounds[0] : executable_bounds[1]]
    if any(character.isspace() for character in command) and not _call_uses_explicit_shell(
        line,
        opening_paren,
        path_suffix,
    ):
        return []

    source_ranges = _argv_source_ranges(
        line,
        opening_paren,
        path_suffix,
        object_command_labels,
    )
    if not source_ranges:
        return []
    return [(verb_start, source_ranges[0][1]), *source_ranges[1:]]


def _launcher_target_ranges(
    line: str,
    verb_start: int,
    path_suffix: str,
) -> list[tuple[int, int]]:
    for launcher in _SHELL_CALL_LAUNCHER.finditer(line):
        if launcher.start() >= verb_start:
            break
        if _is_inside_string_literal(line, launcher.start(), path_suffix):
            continue
        opening_paren = line.find("(", launcher.start(), launcher.end())
        if opening_paren == -1:
            continue
        arguments = _call_arguments(line, opening_paren, path_suffix)
        if not arguments:
            continue
        command_bounds = arguments[0].value_bounds
        first_literal = _quoted_argument_bounds(line, command_bounds[0])
        if (
            first_literal is not None
            and first_literal[1] <= command_bounds[1]
            and _bounds_contain_offset(command_bounds, verb_start)
        ):
            return [command_bounds]

    for launcher in _ARGV_CALL_LAUNCHER.finditer(line):
        if launcher.start() >= verb_start:
            break
        if _is_inside_string_literal(line, launcher.start(), path_suffix):
            continue
        opening_paren = line.find("(", launcher.start(), launcher.end())
        if opening_paren == -1:
            continue
        ranges = _argv_execution_target_ranges(
            line,
            opening_paren,
            verb_start,
            path_suffix,
            (
                _BUN_OBJECT_COMMAND_LABELS
                if launcher.group("bun") is not None
                else _NO_ARGUMENT_LABELS
            ),
        )
        if ranges:
            return ranges

    if path_suffix == ".py":
        for launcher in _PYTHON_EXEC_CALL_LAUNCHER.finditer(line):
            if launcher.start() >= verb_start:
                break
            if _is_inside_string_literal(line, launcher.start(), path_suffix):
                continue
            opening_paren = line.find("(", launcher.start(), launcher.end())
            if opening_paren == -1:
                continue
            arguments = _call_arguments(line, opening_paren, path_suffix)
            if not arguments:
                continue
            source_bounds = _quoted_argument_bounds(
                line,
                arguments[0].value_bounds[0],
            )
            if source_bounds is None:
                continue
            ranges = _nested_network_source_target_ranges(
                line,
                source_bounds,
                verb_start,
                ".py",
            )
            if ranges:
                return ranges

    if path_suffix == ".sh":
        command_word = _shell_command_word_bounds(line, verb_start)
        if command_word is not None:
            executable, _ = _shell_word_value_and_bounds(
                line,
                command_word,
            )
            spec = _interpreter_source_spec(executable)
            if spec is not None:
                bounds = _interpreter_command_source_bounds(
                    line,
                    command_word[1],
                    spec,
                )
                if bounds is not None and _bounds_contain_offset(
                    bounds,
                    verb_start,
                ):
                    statement_start, _ = _shell_command_region_bounds(
                        line,
                        verb_start,
                    )
                    nested_ranges = _nested_network_source_target_ranges(
                        line,
                        bounds,
                        verb_start,
                        ".sh",
                    )
                    if nested_ranges:
                        return [(statement_start, nested_ranges[-1][1])]
    else:
        for launcher in _SHELL_COMMAND_LAUNCHER.finditer(line):
            if launcher.start() >= verb_start:
                break
            if _is_inside_string_literal(
                line,
                launcher.start(),
                path_suffix,
            ):
                continue
            bounds = _interpreter_command_source_bounds(
                line,
                launcher.end(),
                _SHELL_SOURCE_SPEC,
            )
            if bounds is not None and _bounds_contain_offset(
                bounds,
                verb_start,
            ):
                return [bounds]

    if path_suffix == ".sh":
        for launcher in _SHELL_EVAL_LAUNCHER.finditer(line):
            if launcher.start() >= verb_start:
                break
            command_word = _shell_command_word_bounds(line, launcher.start())
            if command_word is None or not _bounds_contain_offset(
                command_word,
                launcher.start(),
            ):
                continue
            ranges = _shell_eval_target_ranges(
                line,
                launcher.end(),
                verb_start,
            )
            if ranges:
                return ranges
    return []


def _network_target_spec(matched_verb: str) -> _NetworkTargetSpec:
    return next(
        spec
        for spec in _NETWORK_TARGET_SPECS
        if spec.verb_pattern.search(matched_verb)
    )


def _fluent_client_kind(matched_verb: str) -> Optional[str]:
    normalized = matched_verb.lstrip().lower()
    if normalized.startswith("axios.create"):
        return "axios"
    if normalized.startswith(("httpx.client", "httpx.asyncclient")):
        return "httpx"
    return None


def _fluent_terminal_opening_paren(
    line: str,
    constructor_opening_paren: int,
    client_kind: str,
    path_suffix: str,
) -> Optional[int]:
    constructor_end = _call_end(
        line,
        constructor_opening_paren,
        path_suffix,
    )
    if constructor_end >= len(line):
        return None
    terminal_start = constructor_end + 1
    # A constructor can be wrapped in one or more grouping parentheses before
    # the fluent request method (for example ``(axios.create(...)).get(...)``).
    # Skip only closing delimiters and whitespace here; the constructor call
    # itself was already bounded by ``_call_end``.
    while terminal_start < len(line):
        if line[terminal_start].isspace() or line[terminal_start] == ")":
            terminal_start += 1
            continue
        break
    terminal = _FLUENT_TERMINAL_CALLS[client_kind].match(
        line,
        terminal_start,
    )
    return terminal.end() - 1 if terminal is not None else None


def _fluent_base_target_ranges(
    line: str,
    constructor_opening_paren: Optional[int],
    terminal_target: _CallArgument,
    path_suffix: str,
) -> list[tuple[int, int]]:
    """Return a fluent client's base URL when its request target is relative."""
    if constructor_opening_paren is None:
        return []
    target_start, target_end = terminal_target.value_bounds
    if _URL.search(line[target_start:target_end]):
        return []

    base_target = _fluent_constructor_base_target(
        line,
        constructor_opening_paren,
        path_suffix,
    )
    return [base_target.value_bounds] if base_target is not None else []


def _fluent_constructor_base_target(
    source: str,
    constructor_opening_paren: int,
    path_suffix: str,
) -> Optional[_CallArgument]:
    """Return a fluent constructor's explicit base-URL argument."""
    constructor_arguments = _call_arguments(
        source,
        constructor_opening_paren,
        path_suffix,
    )
    candidates = list(constructor_arguments)
    for argument in constructor_arguments:
        candidates.extend(
            _object_properties(source, argument.value_bounds, path_suffix)
        )
    return _select_labeled_argument(
        candidates,
        _NETWORK_BASE_TARGET_LABELS,
    )


def _javascript_assignment_is_instance_field(
    source: str,
    constructor_start: int,
    path_suffix: str,
    match: re.Match[str],
) -> bool:
    """Return whether an assignment declares an instance class field."""
    if (
        path_suffix not in _JAVASCRIPT_SUFFIXES
        or match.group("declaration") is not None
        or "static" in match.group("modifiers").split()
        or "." in match.group("binding")
    ):
        return False

    executable = _executable_code_positions(source, path_suffix)
    brace_stack: list[int] = []
    for index in range(constructor_start):
        if not executable[index]:
            continue
        if source[index] == "{":
            brace_stack.append(index)
        elif source[index] == "}" and brace_stack:
            brace_stack.pop()
    if not brace_stack:
        return False

    class_brace = brace_stack[-1]
    window_start = max(0, class_brace - 2048)
    declaration = "".join(
        source[index] if executable[index] else " "
        for index in range(window_start, class_brace)
    )
    return bool(re.search(r"\bclass\b[^{};]*$", declaration))


def _javascript_brace_depth_at(
    source: str,
    offset: int,
    executable: bytes,
) -> int:
    """Return the executable-brace nesting at a JavaScript source offset."""
    depth = 0
    for index in range(min(offset, len(source))):
        if not executable[index]:
            continue
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth = max(0, depth - 1)
    return depth


def _javascript_brace_chain_at(
    source: str,
    offset: int,
    executable: bytes,
) -> tuple[int, ...]:
    """Return the opening-brace chain containing a JavaScript source offset."""
    stack: list[int] = []
    for index in range(min(offset, len(source))):
        if not executable[index]:
            continue
        if source[index] == "{":
            stack.append(index)
        elif source[index] == "}" and stack:
            stack.pop()
    return tuple(stack)


def _javascript_call_is_shadowed(
    source: str,
    call_start: int,
    binding: _FluentClientBinding,
    executable: bytes,
) -> bool:
    """Return whether a stored client name is shadowed at a JavaScript call."""
    if binding.is_instance_property or "." in binding.name:
        return False
    call_chain = _javascript_brace_chain_at(source, call_start, executable)
    declaration_pattern = re.compile(
        rf"\b(?:const|let|var)\s+{re.escape(binding.name)}\b"
    )
    for declaration in declaration_pattern.finditer(
        source,
        binding.constructor_end + 1,
        call_start,
    ):
        if not executable[declaration.start()]:
            continue
        declaration_chain = _javascript_brace_chain_at(
            source,
            declaration.start(),
            executable,
        )
        if (
            len(declaration_chain) > (binding.binding_brace_depth or 0)
            and call_chain[: len(declaration_chain)] == declaration_chain
        ):
            return True

    function_pattern = re.compile(
        r"\bfunction(?:\s+[A-Za-z_$][A-Za-z0-9_$]*)?\s*\("
    )
    for function in function_pattern.finditer(source, 0, call_start):
        opening_paren = source.find("(", function.start(), function.end())
        closing_paren = _call_end(source, opening_paren, ".ts")
        cursor = closing_paren + 1
        while cursor < len(source) and source[cursor].isspace():
            cursor += 1
        if cursor >= len(source) or source[cursor] != "{":
            continue
        function_chain = _javascript_brace_chain_at(
            source,
            cursor + 1,
            executable,
        )
        if not function_chain or function_chain[-1] not in call_chain:
            continue
        parameters = source[opening_paren + 1 : closing_paren]
        if re.search(
            rf"(?:^|,)\s*{re.escape(binding.name)}\b",
            parameters,
        ):
            return True

    arrow_pattern = re.compile(
        rf"(?:\(\s*(?P<parameters>[^()]*)\s*\)|(?P<parameter>[A-Za-z_$][A-Za-z0-9_$]*))\s*=>"
    )
    for arrow in arrow_pattern.finditer(source, 0, call_start):
        parameters = arrow.group("parameters")
        parameter = arrow.group("parameter")
        if parameters is not None:
            has_binding = bool(
                re.search(
                    rf"(?:^|,)\s*{re.escape(binding.name)}\b",
                    parameters,
                )
            )
        else:
            has_binding = parameter == binding.name
        if not has_binding:
            continue
        body_start = arrow.end()
        while body_start < len(source) and source[body_start].isspace():
            body_start += 1
        if body_start < len(source) and source[body_start] == "{":
            body_chain = _javascript_brace_chain_at(
                source,
                body_start + 1,
                executable,
            )
            if body_chain and body_chain[-1] in call_chain:
                return True
        else:
            body_end = len(source)
            for separator in (";", "\n"):
                candidate = source.find(separator, body_start)
                if candidate != -1:
                    body_end = min(body_end, candidate)
            if body_start <= call_start < body_end:
                return True
    return False


def _fluent_assignment_binding(
    source: str,
    constructor_start: int,
    constructor_end: int,
    path_suffix: str,
) -> Optional[tuple[str, str, bool]]:
    """Return a simple assignment or Python context-manager binding."""
    window_floor = max(0, constructor_start - 512)
    window_start = source.rfind("\n", 0, window_floor) + 1
    match = _FLUENT_CLIENT_ASSIGNMENT.search(
        source[window_start:constructor_start]
    )
    if match is not None:
        binding = re.sub(r"\s*\.\s*", ".", match.group("binding"))
        is_instance_field = _javascript_assignment_is_instance_field(
            source,
            constructor_start,
            path_suffix,
            match,
        )
        if is_instance_field:
            binding = f"this.{binding}"
        return binding, match.group("indent"), is_instance_field

    if path_suffix != ".py":
        return None
    line_end = source.find("\n", constructor_end)
    if line_end == -1:
        line_end = len(source)
    context_binding = re.match(
        r"\s+as\s+([A-Za-z_][A-Za-z0-9_]*)\s*:",
        source[constructor_end + 1 : line_end],
    )
    if context_binding is None:
        return None
    body_start = line_end + 1
    while body_start < len(source):
        body_end = source.find("\n", body_start)
        if body_end == -1:
            body_end = len(source)
        body_line = source[body_start:body_end]
        if body_line.strip():
            body_indent = re.match(r"[ \t]*", body_line)
            if body_indent is not None:
                return context_binding.group(1), body_indent.group(0), False
            return None
        body_start = body_end + 1
    return None


def _python_binding_scope_end(
    source: str,
    constructor_end: int,
    binding_indent: str,
) -> int:
    """Bound a local Python binding to its indentation scope."""
    if not binding_indent:
        return len(source)
    line_start = source.find("\n", constructor_end)
    if line_start == -1:
        return len(source)
    line_start += 1
    while line_start < len(source):
        line_end = source.find("\n", line_start)
        if line_end == -1:
            line_end = len(source)
        physical_line = source[line_start:line_end]
        if physical_line.strip():
            indent = re.match(r"[ \t]*", physical_line)
            if indent is not None and len(indent.group(0)) < len(binding_indent):
                return line_start
        line_start = line_end + 1
    return len(source)


def _python_instance_binding_scope_bounds(
    source: str,
    constructor_start: int,
    constructor_end: int,
    binding_indent: str,
) -> tuple[int, int]:
    """Bound a self property to its owning Python class."""
    line_start = source.rfind("\n", 0, constructor_start) + 1
    while line_start > 0:
        previous_end = line_start - 1
        previous_start = source.rfind("\n", 0, previous_end) + 1
        physical_line = source[previous_start:previous_end]
        stripped = physical_line.lstrip()
        indent_width = len(physical_line) - len(stripped)
        if indent_width < len(binding_indent) and re.match(
            r"class\b.*:\s*$",
            stripped,
        ):
            scope_start = previous_end + 1
            scan_start = source.find("\n", constructor_end)
            if scan_start == -1:
                return scope_start, len(source)
            scan_start += 1
            while scan_start < len(source):
                scan_end = source.find("\n", scan_start)
                if scan_end == -1:
                    scan_end = len(source)
                candidate = source[scan_start:scan_end]
                if candidate.strip():
                    candidate_indent = len(candidate) - len(candidate.lstrip())
                    if candidate_indent <= indent_width:
                        return scope_start, scan_start
                scan_start = scan_end + 1
            return scope_start, len(source)
        line_start = previous_start
    return (
        constructor_end + 1,
        _python_binding_scope_end(
            source,
            constructor_end,
            binding_indent,
        ),
    )


def _python_call_is_shadowed(
    source: str,
    call_start: int,
    binding_name: str,
    binding_indent: str,
    reassignment_pattern: re.Pattern[str],
    executable: bytes,
) -> bool:
    """Return whether a Python stored-client call is shadowed in its function."""
    call_line_start = source.rfind("\n", 0, call_start) + 1
    call_line = source[call_line_start:]
    call_indent_match = re.match(r"[ \t]*", call_line)
    call_indent = call_indent_match.group(0) if call_indent_match else ""
    if len(call_indent) <= len(binding_indent):
        return False

    function_start: Optional[int] = None
    function_indent = ""
    scan_line_start = call_line_start
    while scan_line_start > 0:
        previous_end = scan_line_start - 1
        previous_start = source.rfind("\n", 0, previous_end) + 1
        previous_line = source[previous_start:previous_end]
        stripped = previous_line.lstrip()
        indent = previous_line[: len(previous_line) - len(stripped)]
        if stripped and re.match(r"(?:async\s+)?def\b", stripped):
            if len(indent) < len(call_indent):
                function_start = previous_start
                function_indent = indent
                break
        scan_line_start = previous_start
    if function_start is None:
        return False

    function_header_end = source.find("\n", function_start, call_start)
    if function_header_end == -1:
        function_header_end = call_start
    function_header = source[function_start:function_header_end]
    if re.search(
        rf"\b(?:async\s+)?def\s+\w+\s*\([^)]*\b{re.escape(binding_name)}\b",
        function_header,
    ):
        return True

    function_end = _python_binding_scope_end(
        source,
        function_start,
        function_indent,
    )
    body_start = source.find("\n", function_start, function_end)
    if body_start == -1:
        return False
    body_start += 1

    nested_function_ranges: list[tuple[int, int]] = []
    line_start = body_start
    while line_start < function_end:
        line_end = source.find("\n", line_start, function_end)
        if line_end == -1:
            line_end = function_end
        physical_line = source[line_start:line_end]
        stripped = physical_line.lstrip()
        indent = physical_line[: len(physical_line) - len(stripped)]
        if stripped and len(indent) > len(function_indent) and re.match(
            r"(?:async\s+)?def\b",
            stripped,
        ):
            nested_function_ranges.append(
                (
                    line_start,
                    _python_binding_scope_end(source, line_start, indent),
                )
            )
        line_start = line_end + 1

    for reassignment in reassignment_pattern.finditer(
        source,
        body_start,
        function_end,
    ):
        if not executable[reassignment.start()]:
            continue
        if any(
            nested_start <= reassignment.start() < nested_end
            for nested_start, nested_end in nested_function_ranges
        ):
            continue
        assignment_line_start = source.rfind("\n", 0, reassignment.start()) + 1
        assignment_line = source[assignment_line_start:]
        assignment_indent_match = re.match(r"[ \t]*", assignment_line)
        assignment_indent = (
            assignment_indent_match.group(0)
            if assignment_indent_match
            else ""
        )
        if len(assignment_indent) > len(function_indent):
            return True
    return False


def _javascript_binding_scope_bounds(
    source: str,
    constructor_start: int,
    constructor_end: int,
    binding_name: str,
    path_suffix: str,
) -> tuple[int, int]:
    """Bound a JavaScript binding to its enclosing brace scope."""
    executable = _executable_code_positions(source, path_suffix)
    brace_stack: list[int] = []
    for index in range(constructor_start):
        if not executable[index]:
            continue
        if source[index] == "{":
            brace_stack.append(index)
        elif source[index] == "}" and brace_stack:
            brace_stack.pop()

    binding_depth = max(
        0,
        len(brace_stack) - (1 if binding_name.startswith("this.") else 0),
    )
    scope_start = brace_stack[binding_depth - 1] + 1 if binding_depth else 0
    brace_depth = len(brace_stack)
    for index in range(constructor_end + 1, len(source)):
        if not executable[index]:
            continue
        if source[index] == "{":
            brace_depth += 1
        elif source[index] == "}":
            brace_depth -= 1
            if brace_depth < binding_depth:
                return scope_start, index
    return scope_start, len(source)


def _fluent_binding_scope(
    source: str,
    constructor_start: int,
    constructor_end: int,
    binding_name: str,
    binding_indent: str,
    path_suffix: str,
    is_javascript_class_field: bool,
) -> tuple[int, int, bool]:
    if path_suffix == ".py":
        if binding_name.startswith("self."):
            scope_start, scope_end = _python_instance_binding_scope_bounds(
                source,
                constructor_start,
                constructor_end,
                binding_indent,
            )
            return scope_start, scope_end, True
        return (
            constructor_end + 1,
            _python_binding_scope_end(
                source,
                constructor_end,
                binding_indent,
            ),
            False,
        )
    scope_start, scope_end = _javascript_binding_scope_bounds(
        source,
        constructor_start,
        constructor_end,
        "" if is_javascript_class_field else binding_name,
        path_suffix,
    )
    is_instance_property = binding_name.startswith("this.")
    return (
        scope_start if is_instance_property else constructor_end + 1,
        scope_end,
        is_instance_property,
    )


def _stored_fluent_client_bindings(
    source: str,
    path_suffix: str,
) -> list[_FluentClientBinding]:
    """Find stored clients and their optional hardcoded base URL."""
    if path_suffix != ".py" and path_suffix not in _JAVASCRIPT_SUFFIXES:
        return []
    executable = _executable_code_positions(source, path_suffix)
    bindings: list[_FluentClientBinding] = []
    for constructor in _NETWORK_VERB.finditer(source):
        kind = _fluent_client_kind(constructor.group(0))
        if kind is None or not executable[constructor.start()]:
            continue
        opening_paren = source.rfind(
            "(",
            constructor.start(),
            constructor.end(),
        )
        if opening_paren == -1:
            continue
        base_target = _fluent_constructor_base_target(
            source,
            opening_paren,
            path_suffix,
        )
        constructor_end = _call_end(source, opening_paren, path_suffix)
        assignment = _fluent_assignment_binding(
            source,
            constructor.start(),
            constructor_end,
            path_suffix,
        )
        if assignment is None:
            continue
        name, binding_indent, is_javascript_class_field = assignment
        scope_start, scope_end, is_instance_property = _fluent_binding_scope(
            source,
            constructor.start(),
            constructor_end,
            name,
            binding_indent,
            path_suffix,
            is_javascript_class_field,
        )
        initialization_scope_end: Optional[int] = None
        if is_instance_property:
            if is_javascript_class_field:
                initialization_scope_end = constructor_end
            elif path_suffix == ".py":
                initialization_scope_end = _python_binding_scope_end(
                    source,
                    constructor_end,
                    binding_indent,
                )
            else:
                _, initialization_scope_end = _javascript_binding_scope_bounds(
                    source,
                    constructor.start(),
                    constructor_end,
                    "",
                    path_suffix,
                )
        bindings.append(
            _FluentClientBinding(
                name=name,
                kind=kind,
                binding_indent=binding_indent,
                binding_brace_depth=(
                    _javascript_brace_depth_at(
                        source,
                        constructor.start(),
                        executable,
                    )
                    if path_suffix in _JAVASCRIPT_SUFFIXES
                    else None
                ),
                constructor_end=constructor_end,
                base_target_bounds=(
                    base_target.value_bounds if base_target is not None else None
                ),
                scope_start=scope_start,
                scope_end=scope_end,
                is_instance_property=is_instance_property,
                initialization_scope_end=initialization_scope_end,
            )
        )
    return bindings


def _binding_expression_pattern(binding: str) -> str:
    return r"\s*\.\s*".join(
        re.escape(component)
        for component in binding.split(".")
    )


def _call_object_properties(
    source: str,
    arguments: list[_CallArgument],
    path_suffix: str,
) -> list[_CallArgument]:
    return [
        property_argument
        for argument in arguments
        for property_argument in _object_properties(
            source,
            argument.value_bounds,
            path_suffix,
        )
    ]


def _axios_invocation_method(matched_verb: str) -> Optional[str]:
    match = re.match(
        r"\s*axios(?:\s*\.\s*([A-Za-z]+))?\s*\(",
        matched_verb,
        re.IGNORECASE,
    )
    if match is None:
        return None
    method = (match.group(1) or "call").lower()
    return None if method == "create" else method


def _axios_call_base_target(
    source: str,
    arguments: list[_CallArgument],
    path_suffix: str,
) -> Optional[_CallArgument]:
    return _select_labeled_argument(
        _call_object_properties(source, arguments, path_suffix),
        _NETWORK_BASE_TARGET_LABELS,
    )


def _fluent_method_target(
    source: str,
    opening_paren: int,
    client_kind: str,
    method: str,
    path_suffix: str,
) -> Optional[_CallArgument]:
    arguments = _call_arguments(source, opening_paren, path_suffix)
    candidates = list(arguments)
    if client_kind == "axios" and method == "request":
        candidates.extend(
            _call_object_properties(source, arguments, path_suffix)
        )
    positional_index = (
        1
        if client_kind == "httpx" and method in ("request", "stream")
        else 0
    )
    return _select_call_argument(
        candidates,
        _NETWORK_TARGET_LABELS,
        positional_index,
    )


def _has_executable_match(
    pattern: re.Pattern[str],
    source: str,
    start: int,
    end: int,
    executable: bytes,
    scope_indent: Optional[str] = None,
    scope_brace_depth: Optional[int] = None,
) -> bool:
    for match in pattern.finditer(source, start, end):
        if not executable[match.start()]:
            continue
        if scope_indent is not None:
            line_start = source.rfind("\n", 0, match.start()) + 1
            line_indent = re.match(r"[ \t]*", source[line_start:])
            if line_indent is None or line_indent.group(0) != scope_indent:
                continue
        if scope_brace_depth is not None and _javascript_brace_depth_at(
            source,
            match.start(),
            executable,
        ) != scope_brace_depth:
            continue
        return True
    return False


def _stored_fluent_client_verb_offsets(
    source: str,
    path_suffix: str,
) -> list[int]:
    """Return request offsets for stored clients with a public base URL."""
    executable = _executable_code_positions(source, path_suffix)
    offsets: set[int] = set()
    for binding in _stored_fluent_client_bindings(source, path_suffix):
        expression = _binding_expression_pattern(binding.name)
        method_names = (
            _AXIOS_METHOD_NAMES
            if binding.kind == "axios"
            else _HTTPX_METHOD_NAMES
        )
        method_pattern = re.compile(
            rf"(?<![A-Za-z0-9_$]){expression}"
            rf"\s*\.\s*(?P<method>{'|'.join(method_names)})\s*\("
        )
        reassignment_pattern = re.compile(
            rf"(?<![A-Za-z0-9_$]){expression}"
            r"\s*(?:\:\s*[^=\n;]+)?\s*=(?!=|>)"
        )
        search_start = binding.scope_start
        initialization_reassigned = (
            binding.initialization_scope_end is not None
            and _has_executable_match(
                reassignment_pattern,
                source,
                binding.constructor_end + 1,
                binding.initialization_scope_end,
                executable,
                binding.binding_indent
                if path_suffix == ".py" and not binding.is_instance_property
                else None,
                binding.binding_brace_depth
                if path_suffix in _JAVASCRIPT_SUFFIXES and not binding.is_instance_property
                else None,
            )
        )
        for call in method_pattern.finditer(
            source,
            search_start,
            binding.scope_end,
        ):
            if binding.is_instance_property:
                call_is_in_initialization_scope = (
                    binding.initialization_scope_end is not None
                    and binding.constructor_end < call.start()
                    < binding.initialization_scope_end
                )
                if call_is_in_initialization_scope:
                    if _has_executable_match(
                        reassignment_pattern,
                        source,
                        binding.constructor_end + 1,
                        call.start(),
                        executable,
                    ):
                        continue
                elif initialization_reassigned:
                    continue
            elif _has_executable_match(
                reassignment_pattern,
                source,
                search_start,
                call.start(),
                executable,
                binding.binding_indent
                if path_suffix == ".py"
                else None,
                binding.binding_brace_depth
                if path_suffix in _JAVASCRIPT_SUFFIXES and not binding.is_instance_property
                else None,
            ):
                break
            if not executable[call.start()]:
                continue
            if (
                path_suffix in _JAVASCRIPT_SUFFIXES
                and _javascript_call_is_shadowed(
                    source,
                    call.start(),
                    binding,
                    executable,
                )
            ):
                continue
            if (
                path_suffix == ".py"
                and not binding.is_instance_property
                and _python_call_is_shadowed(
                    source,
                    call.start(),
                    binding.name,
                    binding.binding_indent,
                    reassignment_pattern,
                    executable,
                )
            ):
                continue
            target = _fluent_method_target(
                source,
                call.end() - 1,
                binding.kind,
                call.group("method"),
                path_suffix,
            )
            if target is None:
                continue
            target_start, target_end = target.value_bounds
            target_source = source[target_start:target_end]
            if _URL.search(target_source):
                if _contains_public_network_url(target_source):
                    offsets.add(call.start())
                continue
            if binding.kind == "axios":
                call_arguments = _call_arguments(
                    source,
                    call.end() - 1,
                    path_suffix,
                )
                base_override = _axios_call_base_target(
                    source,
                    call_arguments,
                    path_suffix,
                )
                if base_override is not None:
                    base_start, base_end = base_override.value_bounds
                    base_source = source[base_start:base_end]
                    if _URL.search(base_source):
                        if _contains_public_network_url(base_source):
                            offsets.add(call.start())
                        continue
            if binding.base_target_bounds is not None:
                base_start, base_end = binding.base_target_bounds
                if _contains_public_network_url(source[base_start:base_end]):
                    offsets.add(call.start())
    return sorted(offsets)


def _direct_network_target_ranges(
    line: str,
    match: re.Match[str],
    path_suffix: str,
) -> list[tuple[int, int]]:
    matched_verb = match.group(0).lower()
    if matched_verb.strip() == "curl":
        if path_suffix == ".sh":
            command_word = _shell_command_word_bounds(line, match.start())
            if command_word is None or not _bounds_contain_offset(
                command_word,
                match.start(),
            ):
                return []
            command, _ = _shell_word_value_and_bounds(line, command_word)
            if command.rsplit("/", 1)[-1] != "curl":
                return []
            statement_start, statement_end = _shell_command_region_bounds(
                line,
                match.start(),
            )
            return [(statement_start, statement_end)]

        statement_end = line.find("\n", match.start())
        return [(match.start(), len(line) if statement_end == -1 else statement_end)]

    opening_paren = line.rfind("(", match.start(), match.end())
    if opening_paren == -1:
        following = match.end()
        while following < len(line) and line[following].isspace():
            following += 1
        if following < len(line) and line[following] == "(":
            opening_paren = following
    if opening_paren == -1:
        return []

    if ".open" in matched_verb and not _is_xhr_open_call(line, match):
        return []

    constructor_opening_paren: Optional[int] = None
    if client_kind := _fluent_client_kind(matched_verb):
        constructor_opening_paren = opening_paren
        opening_paren = _fluent_terminal_opening_paren(
            line,
            constructor_opening_paren,
            client_kind,
            path_suffix,
        )
        if opening_paren is None:
            return []

    arguments = _call_arguments(line, opening_paren, path_suffix)
    axios_method = _axios_invocation_method(matched_verb)
    target_arguments = list(arguments)
    if axios_method in ("call", "request"):
        target_arguments.extend(
            _call_object_properties(line, arguments, path_suffix)
        )
    target_verb = line[match.start() : opening_paren + 1]
    spec = _network_target_spec(target_verb)
    positional_index = spec.positional_index
    if matched_verb.strip().startswith("superagent"):
        positional_arguments = [
            argument
            for argument in target_arguments
            if argument.label is None
        ]
        if len(positional_arguments) >= 2:
            positional_index = 1
    target = _select_call_argument(
        target_arguments,
        spec.labels,
        positional_index,
    )
    if target is None:
        return []
    fluent_base_ranges = _fluent_base_target_ranges(
        line,
        constructor_opening_paren,
        target,
        path_suffix,
    )
    target_start, target_end = target.value_bounds
    if (
        client_kind == "axios"
        and not _URL.search(line[target_start:target_end])
    ):
        base_override = _axios_call_base_target(
            line,
            arguments,
            path_suffix,
        )
        if base_override is not None:
            base_start, base_end = base_override.value_bounds
            if _URL.search(line[base_start:base_end]):
                fluent_base_ranges = [base_override.value_bounds]
    target_ranges = [
        target.value_bounds,
        *fluent_base_ranges,
    ]
    if axios_method is not None and not _URL.search(line[target_start:target_end]):
        base_target = _axios_call_base_target(
            line,
            arguments,
            path_suffix,
        )
        if base_target is not None:
            target_ranges.append(base_target.value_bounds)
    return target_ranges


def _is_callable_declaration(
    line: str,
    match: re.Match[str],
    path_suffix: str,
) -> bool:
    """Return whether a generic request-shaped match declares a callable."""
    prefix = line[: match.start()]
    if re.search(r"\b(?:async\s+)?function\s*$|\b(?:def|func)\s*$", prefix):
        return True

    opening_paren = line.find("(", match.start(), match.end())
    if opening_paren == -1:
        return False
    closing_paren = _call_end(line, opening_paren, path_suffix)
    cursor = closing_paren + 1
    while cursor < len(line) and line[cursor].isspace():
        cursor += 1
    if line.startswith("=>", cursor):
        return True
    if path_suffix in _JAVASCRIPT_SUFFIXES and cursor < len(line) and line[cursor] == "{":
        return True
    if path_suffix in _JAVASCRIPT_SUFFIXES and cursor < len(line) and line[cursor] == ":":
        brace = line.find("{", cursor)
        semicolon = line.find(";", cursor)
        return brace != -1 and (semicolon == -1 or brace < semicolon)
    return False


def _is_xhr_open_call(
    line: str,
    match: re.Match[str],
) -> bool:
    """Return whether a receiver is known or initialized as XMLHttpRequest."""
    prefix = line[: match.start()].rstrip()
    receiver_match = re.search(
        r"(?P<receiver>[A-Za-z_$][A-Za-z0-9_$]*(?:\s*\.\s*[A-Za-z_$][A-Za-z0-9_$]*)*)\s*$",
        prefix,
    )
    if receiver_match is None:
        receiver_match = re.search(
            r"\(\s*(?P<receiver>[A-Za-z_$][A-Za-z0-9_$]*(?:\s*\.\s*[A-Za-z_$][A-Za-z0-9_$]*)*)\s*\)$",
            prefix,
        )
    if receiver_match is None:
        return bool(
            re.search(
                r"(?:\(\s*)?new\s+XMLHttpRequest\s*\(\s*\)\s*\)?$",
                prefix,
                re.IGNORECASE,
            )
        )
    receiver = re.sub(r"\s*\.\s*", ".", receiver_match.group("receiver"))
    receiver_pattern = r"\s*\.\s*".join(
        re.escape(component)
        for component in receiver.split(".")
    )
    return bool(
        re.search(
            rf"(?:\b(?:const|let|var)\s+)?{receiver_pattern}\s*=\s*new\s+XMLHttpRequest\s*\(",
            prefix,
            re.IGNORECASE,
        )
    )


def _network_target_ranges(
    line: str,
    match: re.Match[str],
    path_suffix: str,
) -> list[tuple[int, int]]:
    verb_start = match.start()
    if _is_callable_declaration(line, match, path_suffix):
        return []
    if path_suffix == ".sh":
        env_split_source = _shell_env_split_source_bounds(line, verb_start)
        if env_split_source is not None:
            env_split_ranges = _nested_network_source_target_ranges(
                line,
                env_split_source,
                verb_start,
                ".sh",
            )
            if env_split_ranges:
                return env_split_ranges
            if _bounds_contain_offset(env_split_source, verb_start):
                statement_start, statement_end = _shell_command_region_bounds(
                    line,
                    verb_start,
                )
                command_ranges = _nested_network_source_target_ranges(
                    line,
                    env_split_source,
                    verb_start,
                    ".sh",
                    require_public_url=False,
                )
                if command_ranges and _contains_public_network_url(
                    line[statement_start:statement_end]
                ):
                    return [(statement_start, statement_end)]
                return []
    if path_suffix == ".sh" and match.group(0).lower().strip() == "curl":
        direct_ranges = _direct_network_target_ranges(line, match, path_suffix)
        if direct_ranges:
            return direct_ranges
        return _launcher_target_ranges(line, verb_start, path_suffix)
    if _is_inside_string_literal(line, verb_start, path_suffix):
        return _launcher_target_ranges(line, verb_start, path_suffix)
    return _direct_network_target_ranges(line, match, path_suffix)


# The call an assertion's message argument belongs to: `#expect(`, `XCTAssertLessThan(`, `assertLess(`, ...
_ASSERT_CALL_NAME = re.compile(r"(?:#expect|#require|\bXCTAssert\w*|\bassert\w*|\bexpect|\bprecondition\w*)\s*$")


def _in_assertion_message(line: str, offset: int, executable: bytes) -> bool:
    """Whether OFFSET sits in a string literal that is an assertion's message argument.

    The message is a string right after a top-level comma of the assertion: one inside the assertion call's own
    parentheses (`#expect(x < 1, "duration ...")`) or, with no bracket open, a Python `assert x, "..."`. A
    string anywhere else is code's data and still counts: a key (`stats["elapsed_ms"]`), `getattr(r, "elapsed")`.
    """
    if offset >= len(executable) or executable[offset]:
        return False
    start = offset
    while start > 0 and not executable[start - 1]:
        start -= 1
    before = start - 1
    while before >= 0 and line[before].isspace():
        before -= 1
    if before < 0 or line[before] != ",":
        return False
    stack: list[int] = []
    for index in range(before):
        if not executable[index]:
            continue
        character = line[index]
        if character in "([{":
            stack.append(index)
        elif character in ")]}" and stack:
            stack.pop()
    if not stack:
        return bool(re.match(r"\s*assert\b", line))
    if len(stack) != 1 or line[stack[0]] != "(":
        return False
    return bool(_ASSERT_CALL_NAME.search(line[: stack[0]]))


def detect_assert_on_duration(line: str, path_suffix: str = "") -> bool:
    if not _is_assertion_line(line):
        return False
    # A duration word in the assertion's message (`#expect(..., "duration \(t) s")`) measures nothing: a token
    # there does not count. A token in code, or in a string the code reads (`stats["elapsed_ms"]`), does.
    tokens = list(_DURATION_TOKEN.finditer(line))
    if not tokens or not _NUMERIC_LITERAL.search(line):
        return False
    executable = _executable_code_positions(line, path_suffix)
    if all(_in_assertion_message(line, match.start(), executable) for match in tokens):
        return False
    # A latency assertion is a ONE-SIDED bound on a measured clock value: a
    # threshold comparison (`elapsed < 5`, `t > 0.18`) or a Less/Greater assert
    # helper (`XCTAssertLessThan(elapsed, 250)`). We deliberately do NOT treat an
    # exact-equality assert as a latency assert: `XCTAssertEqual(x.duration,
    # 0.225, accuracy:)` and `hidden_duration_ms == 11250` verify a CONFIGURED
    # constant, which is deterministic. Only a one-sided wall-clock bound flakes.
    has_threshold_compare = bool(_DURATION_COMPARE.search(line))
    has_relational_assert = bool(
        re.search(
            r"XCTAssert(?:LessThan\w*|GreaterThan\w*)"
            r"|\bassert(?:Less|Greater)\w*\b",
            line,
        )
    )
    return has_threshold_compare or has_relational_assert


# ---------------------------------------------------------------------------
# assert-on-duration through a name: a clock difference stored on one line and bounded on a later one
# ---------------------------------------------------------------------------

# A call that reads a clock. Python, Swift and JavaScript/TypeScript (the scanned languages).
_CLOCK_READ = re.compile(
    r"""(?x)
    \b(?:time\.)?(?:perf_counter|monotonic|process_time|thread_time)(?:_ns)?\s*\(
  | \btime\.time(?:_ns)?\s*\(
  | \b(?:loop|get_running_loop\(\)|get_event_loop\(\))\.time\s*\(
  | \bdatetime\.(?:datetime\.)?(?:now|utcnow)\s*\(
  | \bDate\.now\s*\(
  | \bperformance\.now\s*\(
  | \bprocess\.hrtime(?:\.bigint)?\s*\(
  | \bnew\s+Date\s*\(\s*\)
  | DispatchTime\.now\s*\(
  | \bCACurrentMediaTime\s*\(
  | \bCFAbsoluteTimeGetCurrent\s*\(
  | \bmach_absolute_time\s*\(
  | \bProcessInfo\.processInfo\.systemUptime\b
  | \bDate\s*\(\s*\)
  | \b(?:Continuous|Suspending)Clock\s*\(\s*\)\.now\b
  | [Cc]lock\.now\b                  # clock.now, ContinuousClock.now, testClock.now
    """
)
# A clock difference in one call, with no `-`: Date().timeIntervalSince(t0), t0.timeIntervalSinceNow,
# start.duration(to: .now), process.hrtime(start).
_CLOCK_DIFFERENCE_CALL = re.compile(
    r"""(?x)
    \.timeIntervalSince(?:Now\b|\s*\()
  | \.duration\s*\(\s*to\s*:
  | \bprocess\.hrtime\s*\(\s*\w
    """
)
# Literal text one of the two patterns above needs: a cheap test that a file reads no clock at all.
_CLOCK_KEYS = (
    "perf_counter", "monotonic", "process_time", "thread_time", "time(", "time_ns(", "now", "hrtime", "Date",
    "CACurrentMediaTime", "CFAbsoluteTimeGetCurrent", "mach_absolute_time", "systemUptime", "timeIntervalSince",
    "duration",
)
_PY_ASSIGNMENT = re.compile(r"^\s*([A-Za-z_]\w*)\s*(?::\s*[\w\[\]., |]+)?=(?!=)\s*(\S.*)$")
_BRACE_ASSIGNMENT = re.compile(r"^\s*(?:(?:let|var|const)\s+)?([A-Za-z_]\w*)\s*(?::\s*[^=]+)?=(?![=>])\s*(\S.*)$")
_DECLARATION = re.compile(r"^\s*(?:let|var|const)\s")
_PY_DEF = re.compile(r"^(\s*)(?:async\s+)?def\s")
_RELATIONAL_HELPER = re.compile(
    r"\b(?:XCTAssert(?:LessThan|GreaterThan)\w*|assert(?:Less|Greater)\w*|toBe(?:LessThan|GreaterThan)\w*)\s*\("
)
_ASSERT_OPENING = re.compile(r"(?:#expect|#require|\bXCTAssert\w*|\bself\.assert\w*|\bassert\w*|\bexpect)\s*\(")
_RELATIONAL_OPERATOR = re.compile(r"(?<![<>=!\-])(?:<=|>=|<|>)(?![=>])")
_ABSOLUTE_BOUND = re.compile(r"(?<![\w.$])\d[\d_]*(?:\.\d+)?|\.(?:nanoseconds|microseconds|milliseconds|seconds)\s*\(")


def _top_level_args(text: str, start: int) -> tuple[list[str], int]:
    """The comma-separated arguments of the call whose `(` is at START, and the index after its `)`.

    A string literal is skipped whole, its interpolations with it: an argument that starts with one is a message.
    """
    args: list[str] = []
    depth = 0
    arg_start = start + 1
    index = start
    while index < len(text):
        character = text[index]
        if character in "\"'`":
            end = index + 1
            while end < len(text) and text[end] != character:
                end += 2 if text[end] == "\\" else 1
            index = end + 1
            continue
        if character in "([{":
            depth += 1
        elif character in ")]}":
            depth -= 1
            if depth == 0:
                args.append(text[arg_start:index])
                return args, index + 1
        elif character == "," and depth == 1:
            args.append(text[arg_start:index])
            arg_start = index + 1
        index += 1
    args.append(text[arg_start:])
    return args, len(text)


def _is_message(arg: str) -> bool:
    return bool(re.match(r"\s*(?:[A-Za-z]{1,2})?[\"'`]", arg))


def _names_in(text: str, names: set[str]) -> set[str]:
    return {word for word in re.findall(r"(?<![\w.])[A-Za-z_]\w*", text) if word in names}


def _is_timing_ratio(side: str, timings: set[str]) -> bool:
    """A timing divided by another timing (the scaling check): `took_4n / took_n`, `a / max(b, 1e-9)`."""
    slash = side.find("/")
    return slash >= 0 and bool(_names_in(side[slash + 1:], timings) or _CLOCK_READ.search(side[slash + 1:]))


def _bounds_a_timing(side: str, other: str, timings: set[str]) -> bool:
    return (
        # A bound of 0 (`took > 0`, `toBeGreaterThan(0)`) checks that a timing was taken, not how long it was.
        not re.fullmatch(r"[\s(]*0(?:\.0*)?[\s)]*", other)
        and bool(_names_in(side, timings))
        and not _is_timing_ratio(side, timings)
        and not _names_in(other, timings)
        and not _CLOCK_READ.search(other)
    )


def _asserts_absolute_bound_on(line: str, timings: set[str]) -> bool:
    """Whether the assertion on LINE bounds one of TIMINGS (names holding a clock difference) by a fixed amount."""
    if not timings or not _is_assertion_line(line) or not _names_in(line, timings):
        return False
    helper = _RELATIONAL_HELPER.search(line)
    if helper:
        args, after = _top_level_args(line, helper.end() - 1)
        if helper.group(0).startswith("toBe"):
            # expect(took).toBeLessThan(500): the operand is expect's argument.
            opening = re.search(r"\bexpect\s*\(", line[: helper.start()])
            if not opening:
                return False
            subject, _ = _top_level_args(line, opening.end() - 1)
            operands = [subject[0], args[0]]
        else:
            operands = [arg for arg in args if not _is_message(arg)][:2]
        if len(operands) != 2:
            return False
        first, second = operands
        return _bounds_a_timing(first, second, timings) or _bounds_a_timing(second, first, timings)
    opening = _ASSERT_OPENING.search(line)
    if opening:
        args, _ = _top_level_args(line, opening.end() - 1)
        conditions = [arg for arg in args if not _is_message(arg)][:1]
    else:
        bare = re.search(r"\bassert\s+(.*)$", line)
        if not bare:
            return False
        conditions = [_top_level_args("(" + bare.group(1) + ")", 0)[0][0]]
    # Each clause of `a >= 0 && a <= waited` is its own comparison: the 0 bounds `a`, not `waited`.
    clauses = [clause for condition in conditions for clause in re.split(r"&&|\|\||\band\b|\bor\b", condition)]
    for condition in clauses:
        for operator in _RELATIONAL_OPERATOR.finditer(condition):
            left, right = condition[: operator.start()], condition[operator.end():]
            if _bounds_a_timing(left, right, timings) and _ABSOLUTE_BOUND.search(right):
                return True
            if _bounds_a_timing(right, left, timings) and _ABSOLUTE_BOUND.search(left):
                return True
    return False


def _classify_assignment(value: str, timings: set[str], readings: set[str]) -> Optional[str]:
    """'timing' for a clock difference, 'reading' for a bare clock reading, None for anything else."""
    if not (timings or readings) and not any(key in value for key in _CLOCK_KEYS):
        return None
    if _is_timing_ratio(value, timings | readings):
        return None
    if _CLOCK_DIFFERENCE_CALL.search(value):
        # A difference is a duration only when one side is a clock reading: `Date().timeIntervalSince(t0)`,
        # `t0.timeIntervalSinceNow`, `start.duration(to: .now)`, `end.timeIntervalSince(start)` of two readings.
        # Two fixed instants (`Date(timeIntervalSince1970: 10).timeIntervalSince(epoch)`) measure nothing.
        if (
            _CLOCK_READ.search(value)
            or re.search(r"\.timeIntervalSinceNow\b|\bprocess\.hrtime\s*\(|\bto\s*:\s*\.now\b", value)
            or _names_in(value, readings | timings)
        ):
            return "timing"
        return None
    minus = re.search(r"(?<![-=<>*/+eE])-(?![->=])", value)
    if minus:
        left = value[: minus.start()]
        right = value[minus.end():]
        if re.search(r"\btimedelta\b|\b(?:weeks|days|hours|minutes|seconds)\s*=", right):
            return None  # datetime.now() - timedelta(hours=1) is an instant, not a duration
        # A clock reading minus a name (a start), not a timestamp moved by a constant: Date.now() + h - 1_000.
        if (_CLOCK_READ.search(left) or _names_in(left, readings)) and "+" not in left and re.search(r"[A-Za-z]", right):
            return "timing"
        if _names_in(left, timings):
            return "timing"
        return None
    if _names_in(value, timings) and re.search(r"[*/]\s*[\d(]|^\s*\(*\s*\w+\s*\)*\s*[*/]", value):
        return "timing"  # (took) * 1000, took / 1e6: still the same duration
    if _CLOCK_READ.search(value) and not re.search(r"[-+*/]", value):
        return "reading"
    return None


def detect_assert_on_duration_through_name(
    code_lines: list[str], path_suffix: str, text: Optional[str] = None
) -> list[int]:
    """Lines bounding a name that holds a clock difference assigned earlier in the same function.

    `took = time.perf_counter() - started` then `self.assertLess(took, 0.5)`: the line-at-a-time check sees
    neither half on one line. A name holds a timing from its assignment until it is reassigned or its function
    (Python, by indentation) or block (Swift, JavaScript and TypeScript, by braces) ends. A ratio of two timings
    is the scaling check and is not a bound on wall time; a timing that only reaches a log line or an assertion's
    message measures nothing.
    """
    if path_suffix not in (".py", ".swift", ".ts", ".tsx", ".js", ".mjs"):
        return []
    # Most test files read no clock: skip the scope walk for them.
    source = "\n".join(code_lines)
    if not any(key in source for key in _CLOCK_KEYS):
        return []
    python = path_suffix == ".py"
    # Blocks and Python scopes come from the lexer over the raw text (TEXT, else the lines): a brace in a string,
    # a template, a regex literal or a comment opens nothing, and a line that starts inside a Python string ends
    # no scope.
    masked_lines = _masked_lines(text if text is not None else source, path_suffix, with_masked=False)
    # Each scope is (opening indent or brace depth, {name: kind}); module level is the outermost. A kind is
    # "timing", "reading" or None (a name bound to anything else, which shadows an outer timing of that name).
    # A name resolves through every visible scope, innermost first: a block nested in a test still sees the
    # test's `took_n`, and its own `let took` hides the outer one only until the block ends.
    scopes: list[tuple[int, dict[str, Optional[str]]]] = [(-1, {})]
    depth = 0
    flagged: list[int] = []
    for index, line in enumerate(code_lines):
        if not line.strip():
            continue
        lexed = masked_lines[index] if index < len(masked_lines) else _MaskedLine(line, line, ())
        if python and lexed.in_literal:
            continue
        if python:
            indent = len(line) - len(line.lstrip())
            while len(scopes) > 1 and indent <= scopes[-1][0]:
                scopes.pop()
            definition = _PY_DEF.match(line)
            if definition:
                scopes.append((indent, {}))
                continue
        visible: dict[str, Optional[str]] = {}
        for _, bindings in scopes:
            visible.update(bindings)
        timings = {name for name, kind in visible.items() if kind == "timing"}
        readings = {name for name, kind in visible.items() if kind == "reading"}
        if _asserts_absolute_bound_on(line, timings):
            flagged.append(index)
        assignment = (_PY_ASSIGNMENT if python else _BRACE_ASSIGNMENT).match(line)
        if assignment:
            name, value = assignment.group(1), assignment.group(2)
            kind = _classify_assignment(value, timings, readings)
            target = scopes[-1][1]
            if not python and not _DECLARATION.match(line):
                # `took = ...` with no let/var/const rebinds the innermost scope that declared it.
                target = next((bindings for _, bindings in reversed(scopes) if name in bindings), target)
            target[name] = kind
        if not python:
            for _, character in lexed.marks:
                if character == "{":
                    depth += 1
                    scopes.append((depth, {}))
                elif character == "}":
                    if len(scopes) > 1 and scopes[-1][0] == depth:
                        scopes.pop()
                    depth = max(depth - 1, 0)
    return flagged


def detect_live_network_host(line: str, path_suffix: str = "") -> bool:
    # High-precision signal only: an actual http(s):// URL with a public host that
    # is ALSO handed to a network-driving verb on the same line (fetch/axios/
    # requests/urlopen/...). A URL used as a string fixture (markdown builder,
    # canonical-URL assertion, toContain) opens no socket and is not flagged.
    # Bare quoted IPs in data structures are likewise too ambiguous to flag.
    # Loopback/private/CGNAT/RFC2606 hosts are allowed.
    # A verb mentioned inside asserted/rendered text is fixture data, not code
    # that can drive the network. URLs remain inspectable inside string
    # arguments because only the verb's lexical position is filtered here.
    return bool(_live_network_verb_offsets(line, path_suffix))


def _contains_public_network_url(source: str) -> bool:
    for match in _URL.finditer(source):
        host = match.group(1)
        if "." not in host:
            continue  # bare hostname, not a real domain
        if _PRIVATE_HOST.search(host):
            continue
        if _looks_like_ipv4(host) and _is_private_ipv4(host):
            continue
        return True
    return False


def _live_network_verb_offsets(
    source: str,
    path_suffix: str = "",
) -> list[int]:
    if not _contains_public_network_url(source):
        return []
    offsets: list[int] = []
    for match in _NETWORK_VERB.finditer(source):
        target_ranges = _network_target_ranges(source, match, path_suffix)
        if any(
            _contains_public_network_url(source[start:end])
            for start, end in target_ranges
        ):
            offsets.append(match.start())
    return offsets


def _xhr_open_network_verb_offsets(
    source: str,
    path_suffix: str,
) -> list[int]:
    """Return XHR ``open`` offsets whose target is a public network URL."""
    if path_suffix not in _JAVASCRIPT_SUFFIXES:
        return []
    offsets: list[int] = []
    for match in _NETWORK_VERB.finditer(source):
        if ".open" not in match.group(0).lower():
            continue
        if not _is_xhr_open_call(source, match):
            continue
        target_ranges = _network_target_ranges(source, match, path_suffix)
        if any(
            _contains_public_network_url(source[start:end])
            for start, end in target_ranges
        ):
            offsets.append(match.start())
    return offsets


def _looks_like_ipv4(text: str) -> bool:
    parts = text.split(".")
    if len(parts) != 4:
        return False
    try:
        return all(0 <= int(p) <= 255 for p in parts)
    except ValueError:
        return False


def _is_private_ipv4(text: str) -> bool:
    """Loopback, RFC1918, link-local, and CGNAT (100.64.0.0/10) ranges."""
    try:
        a, b, _c, _d = (int(p) for p in text.split("."))
    except ValueError:
        return False
    if a == 127 or a == 0:
        return True
    if a == 10:
        return True
    if a == 192 and b == 168:
        return True
    if a == 172 and 16 <= b <= 31:
        return True
    if a == 169 and b == 254:
        return True
    if a == 100 and 64 <= b <= 127:  # CGNAT (Tailscale)
        return True
    return False


def detect_fixed_port_bind(line: str, suffix: str) -> bool:
    if not _BIND_VERB.search(line):
        return False
    executable = _executable_code_positions(line, suffix)
    if not any(executable[verb.start()] for verb in _BIND_VERB.finditer(line)):
        return False
    for match in _HOST_PORT_TUPLE.finditer(line):
        try:
            port = int(match.group(1))
        except ValueError:
            continue
        if port != 0:
            return True
    return False


def _sleep_in_loop(lines: list[str], idx: int) -> bool:
    """True if the sleep on lines[idx] is plausibly a poll-loop body.

    A poll is allowed: it returns the instant the predicate holds and only the
    deadline bounds failure. The sleep is a poll body when the sleep line itself
    is a loop header, or when an ENCLOSING loop header sits above it.

    Enclosing headers are found by indentation: walking backwards from the sleep,
    a line whose indent is strictly less than every line seen below it (tracked as
    `enclosing_indent`) is a header of a block the sleep lives in. The first such
    header that is a loop (`while` / `for` / `until`) means the sleep is a poll
    body. We stop once indent reaches column 0 (we have left the function), so a
    deeply nested poll loop is still recognized regardless of body length, while a
    flat `sleep(); assert` at the same indent (no enclosing loop) is not.
    """
    if _LOOP_HEADER.search(lines[idx]):
        return True
    sleep_indent = len(lines[idx]) - len(lines[idx].lstrip())
    if sleep_indent == 0:
        return False
    enclosing_indent = sleep_indent
    for j in range(idx - 1, -1, -1):
        prev = lines[j]
        if not prev.strip():
            continue
        prev_indent = len(prev) - len(prev.lstrip())
        # Only lines that dedent past everything seen so far are enclosing
        # headers; siblings and nested lines at >= enclosing_indent are skipped.
        if prev_indent >= enclosing_indent:
            continue
        enclosing_indent = prev_indent
        if _LOOP_HEADER.search(prev):
            return True
        if prev_indent == 0:
            break
    return False


# A one-line JS/TS helper definition (`const settle = () => act(async () => new Promise((r) => setTimeout(r, 0)));`)
# declares a sleep; it runs nothing where it is written, so the lines after it are not gated by it. A call of the
# helper followed by an assertion is a different line, and is not judged here.
_JS_SUFFIXES = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs")
_JS_HELPER_DEFINITION = re.compile(r"^\s*(?:export\s+)?(?:const|let|var)\s+\w+\s*(?::[^=]+)?=\s*(?:async\s*)?\([^)]*\)\s*(?::[^=]+)?=>")


def _sleep_in_one_line_helper(line: str, path_suffix: str) -> bool:
    if path_suffix not in _JS_SUFFIXES or not _JS_HELPER_DEFINITION.search(line):
        return False
    code = line.split("//", 1)[0]
    return code.count("(") == code.count(")") and code.count("{") == code.count("}")


def detect_sleep_then_assert(lines: list[str], idx: int, path_suffix: str) -> bool:
    """Sleep on lines[idx] followed by an assertion within 3 non-blank lines."""
    line = lines[idx]
    is_sleep = False
    matches = list(_SLEEP_CALL.finditer(line))
    if matches:
        # A sleep inside a string or a regex literal (`expect(wait).not.toMatch(/sleep (?!1;)\d/)`) sleeps nothing.
        executable = _executable_code_positions(line, path_suffix)
        is_sleep = any(match.start() >= len(executable) or executable[match.start()] for match in matches)
    if not is_sleep and path_suffix == ".sh":
        is_sleep = bool(_SHELL_BARE_SLEEP.search(line))
    if not is_sleep:
        return False
    if _sleep_in_loop(lines, idx):
        return False
    if _sleep_in_one_line_helper(line, path_suffix):
        return False
    seen = 0
    for j in range(idx + 1, len(lines)):
        nxt = _strip_comment(lines[j], path_suffix)
        if not nxt.strip():
            continue
        seen += 1
        if seen > 3:
            break
        # If we run into a loop header right after the sleep, the following
        # assert is inside a poll, not gated solely by the sleep.
        if _LOOP_HEADER.search(nxt):
            return False
        if _is_assertion_line(nxt):
            return True
    return False


# `for _ in 0..<100 {` / `for _ in 1...256 {` / `for _ in 0..<maxYields {`: a
# loop bounded only by an iteration count, literal or named. A named loop
# variable means per-iteration work, not a poll.
_YIELD_COUNT_LOOP_HEADER = re.compile(
    r"^\s*for\s+_\s+in\s+\(?\s*\d[\d_]*\s*(?:\.\.<|\.\.\.)\s*(?:\d[\d_]*|[A-Za-z_]\w*)\s*\)?\s*\{"
)
_TASK_YIELD = re.compile(r"\bawait\s+Task\.yield\(\s*\)")
_POLL_EXIT = re.compile(r"\b(?:break|return)\b")
# Any clock reading in the body means the loop is already deadline-bounded and
# the count only caps spinning.
_POLL_DEADLINE = re.compile(
    r"\bdeadline\b|\bContinuousClock\b|\bSuspendingClock\b|\bDate\s*\(\s*\)|"
    r"\bDate\.now\b|\bDispatchTime\.now\b|\.now\b|\bCFAbsoluteTimeGetCurrent\b"
)
_CANCELLATION_ONLY_EXIT = re.compile(
    r"^\s*(?:if|guard)\s+!?\s*Task\.isCancelled\s*(?:else\s*)?\{\s*(?:break|return)\b[^}]*\}\s*$"
)
_YIELD_COUNT_LOOP_MAX_LINES = 60


# `a - b <= SOME_MS` (either relational operator, the constant ALL-CAPS and ending in _MS): the subtraction of
# two stamps measured against a named window. streaming-parked-still counted an offset change as the reader's
# while `now.t - now.input <= INPUT_MS`; a starved runner moved a frame past it.
_WALL_CLOCK_WINDOW = re.compile(
    r"[\w.)\]]\s-\s[^;,]*?(?<![<>=!])(?:<=|>=|<|>)(?![=>])\s*[A-Z][A-Z0-9_]*_MS\b"
)
# A clock the test owns and advances by hand is deterministic.
_FAKE_CLOCK_NOW = re.compile(r"\b(?:time|clock|fakeClock|virtualClock|testClock)\.now\s*\(")


def detect_wall_clock_window(line: str, path_suffix: str = "") -> bool:
    """A JS/TS test that compares two time stamps' distance with a named millisecond window."""
    if path_suffix not in _JAVASCRIPT_SUFFIXES or _FAKE_CLOCK_NOW.search(line):
        return False
    return bool(_WALL_CLOCK_WINDOW.search(line))


def detect_yield_count_poll(lines: list[str], idx: int, path_suffix: str) -> bool:
    """A Swift condition poll bounded by a Task.yield() count, not a deadline."""
    if path_suffix != ".swift" or not _YIELD_COUNT_LOOP_HEADER.search(lines[idx]):
        return False
    body: list[str] = []
    depth = 0
    for j in range(idx, min(idx + _YIELD_COUNT_LOOP_MAX_LINES, len(lines))):
        line = lines[j]
        body.append(line)
        depth += line.count("{") - line.count("}")
        if depth <= 0:
            break
    text = "\n".join(body)
    if not _TASK_YIELD.search(text) or _POLL_DEADLINE.search(text):
        return False
    exits = "\n".join(line for line in body if not _CANCELLATION_ONLY_EXIT.match(line))
    return bool(_POLL_EXIT.search(exits))


_GIT_WRITE_VERBS = r"(?:init|commit|clone|fetch|pull|push|am|merge|rebase|cherry-pick|stash)"
# Python: git in an argv list plus a writing subcommand token, or a `git <verb>` shell string.
_PY_GIT_ARGV = re.compile(r"""[\[(,]\s*['"]git['"]\s*[,\]]""")
_PY_GIT_WRITE_TOKEN = re.compile(r"""['"]""" + _GIT_WRITE_VERBS + r"""['"]""")
_PY_GIT_WRITE_STRING = re.compile(r"""['"]git (?:-C \S+ )?(?:-c \S+ )*""" + _GIT_WRITE_VERBS + r"\b")
_PY_TEMP_DIR = re.compile(r"\b(?:TemporaryDirectory|mkdtemp|tmp_path)\b")
# Shell is read through tests/shell_tree.py (the parser vendored byte for byte beside the tests), never by a regex
# over text: a source, a git command, a trap or an assignment is a command of the tree, in the order bash runs them,
# and a here-document body, a quoted string or an echo's argument is none ("the git-fixture lints match text, not
# shell structure", review of cmux#41794). Text the parser cannot read is read the way that fails closed.
_SHELL_TREE_PATH = pathlib.Path(__file__).resolve().parent.parent / "tests" / "shell_tree.py"
# Kept only for a shell file the parser cannot read: its git writes are then found by text, so they still count.
_SH_GIT_WRITE = re.compile(r"(?:^|[\s;&|(`])(?:git|git_q)\s+(?:-C\s+\S+\s+)?(?:-c\s+\S+\s+)*" + _GIT_WRITE_VERBS + r"\b")
_GIT_WRITE_VERB_SET = frozenset(_GIT_WRITE_VERBS[3:-1].split("|"))
# git's options before its subcommand that take the next word.
_GIT_GLOBAL_TAKES = frozenset({"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env", "--super-prefix"})
_MAINTENANCE_OFF = frozenset({"false", "0", "no", "off"})
_GIT_CONFIG_PAIR = re.compile(r"GIT_CONFIG_(KEY|VALUE)_(\d+)")


def _shell_tree():
    """tests/shell_tree.py, loaded once by path (the script runs under python3 -I too)."""
    import importlib.util

    module = sys.modules.get("check_test_determinism_shell_tree")
    if module is None:
        spec = importlib.util.spec_from_file_location("check_test_determinism_shell_tree", _SHELL_TREE_PATH)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
    return module


@lru_cache(maxsize=256)
def _sh_parse(text: str):
    """TEXT's command tree, or None when shell_tree cannot read it."""
    tree = _shell_tree()
    try:
        return tree.parse(text)
    except (tree.Unparsed, RecursionError):
        return None


def _sh_line(text: str, cmd) -> int:
    """0-based line of CMD's first word (or redirection)."""
    start = cmd.words[0].start if cmd.words else cmd.redirects[0].target.start if cmd.redirects else 0
    return text.count("\n", 0, start)


def _sh_unquote(raw: str) -> Optional[str]:
    """RAW, one shell word, after quote removal; each $NAME and ${...} kept as text. None for a $'...' or $"..."
    string or a quote left open. (shell_tree._unquote loops for ever on an open single quote, and a word of a trap's
    or eval's parsed text can end just past the outer word's closing quote.)"""
    out, i, n = [], 0, len(raw)
    while i < n:
        c = raw[i]
        if c == "'":
            j = raw.find("'", i + 1)
            if j < 0:
                return None
            out.append(raw[i + 1:j])
            i = j + 1
        elif c == '"':
            i += 1
            while i < n and raw[i] != '"':
                if raw[i] == "\\" and i + 1 < n and raw[i + 1] in '$`"\\\n':
                    out.append("" if raw[i + 1] == "\n" else raw[i + 1])
                    i += 2
                    continue
                out.append(raw[i])
                i += 1
            if i >= n:
                return None
            i += 1
        elif c == "\\":
            out.append(raw[i + 1:i + 2].replace("\n", ""))
            i += 2
        elif c == "$" and raw[i + 1:i + 2] in ("'", '"'):
            return None
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _sh_value(text: str, word) -> Optional[str]:
    """WORD as bash reads it after quote removal, with each $NAME and ${...} kept as text; None when a command
    substitution is in it or its quoting is not plain ($'...')."""
    if any(True for _ in _shell_tree().subs(word.parts)):
        return None
    return _sh_unquote(text[word.start:word.end])


def _sh_run(text: str, cmd) -> tuple[list, list[Optional[str]]]:
    """The words CMD runs (after its assignments, reserved words and wrappers), its name first, and their values."""
    words = _shell_tree().words_run(text, cmd) or []
    return words, [_sh_value(text, word) for word in words]


def _sh_program(values: list[Optional[str]]) -> str:
    return (values[0] or "").rsplit("/", 1)[-1] if values else ""


def _sh_ordered(text: str, script):
    """SCRIPT's commands in the order this shell runs them: an eval's text in its place, and a function's body where
    the function is called, never where it is defined (a function nobody calls runs nothing). Each call runs the
    definition in effect when it runs: one made later, or replaced since, is not it (hq#9863 review F2). A
    substitution's commands run in a subshell and a trap's action later, so neither is here."""
    for cmd, _ in _sh_ordered_calls(text, script, ()):
        yield cmd


def _sh_ordered_calls(text: str, script, callers: tuple):
    """_sh_ordered's commands, each with the function-call commands it runs inside (outermost first, after CALLERS):
    their NAME=value words are in its environment (hq#9900 review F1)."""
    commands = script.commands
    headers = _sh_function_spans(text, commands)
    active: dict[str, tuple[int, int]] = {}

    def walk(start: int, end: int, calls: tuple, callers: tuple):
        k = start
        while k < end:
            if k in headers:  # a definition runs nothing; from here on, NAME means this body
                name, close = headers[k]
                active[name] = (k, close)
                k = close + 1
                continue
            cmd = commands[k]
            yield cmd, callers
            program = _sh_program(_sh_run(text, cmd)[1])
            if program == "eval":
                for nested in cmd.scripts:
                    yield from _sh_ordered_calls(text, nested, callers)
            name = _sh_called_function(text, cmd)
            body = active.get(name)
            if body is not None and name not in calls and len(calls) < 8:
                yield from walk(body[0] + 1, body[1] + 1, calls + (name,), callers + (cmd,))
            k += 1

    yield from walk(0, len(commands), (), callers)


def _sh_called_function(text: str, cmd) -> str:
    """The name CMD would call as a shell function: its first word after NAME=value words, reserved words and time
    (-p). "" when anything else stands before it: env, nice, exec, timeout, command and builtin never run a shell
    function (`env setup` runs a program named setup from PATH, hq#9863 review F1)."""
    tree = _shell_tree()
    words = cmd.words
    values = [_sh_value(text, word) for word in words]
    k = 0
    while k < len(words):
        if values[k] in tree.KEYWORDS or tree.ASSIGNMENT.match(text, words[k].start):
            k += 1
        elif values[k] == "time":
            k += 1
            while k < len(words) and values[k] in ("-p", "--"):
                k += 1
        else:
            break
    return (values[k] or "") if k < len(words) else ""


def _sh_function_spans(text: str, commands: list) -> dict[int, tuple[str, int]]:
    """Each function definition COMMANDS hold, by the index of its header: (NAME, index of the command that closes its
    { } group). The forms: `NAME()`, `function NAME` on a line of its own, and `function NAME {` / `function NAME()`,
    which the parser keeps as a command with no words and `function NAME` as data (#41891 review F2). A body that is
    not a { } group keeps only its header out."""
    out: dict[int, tuple[str, int]] = {}
    for index, cmd in enumerate(commands):
        values = [_sh_value(text, word) for word in cmd.words]
        data = [_sh_value(text, word) for word in cmd.data]
        if len(values) == 1 and re.match(r"[ \t]*\([ \t]*\)", text[cmd.words[0].end:]):
            name = values[0]
        elif len(values) == 2 and values[0] == "function":
            name = values[1]
        elif not values and len(data) == 2 and data[0] == "function":
            name = data[1]
        else:
            continue
        if not name:
            continue
        depth, opened, close = 0, False, None
        for at in range(index + 1, len(commands)):
            for word in commands[at].words:  # a { or } counts only where a command starts
                raw = text[word.start:word.end]
                if raw == "{":
                    depth, opened = depth + 1, True
                elif raw == "}" and opened:
                    depth -= 1
                    if depth == 0:
                        close = at
                        break
                else:
                    break
            if close is not None or not opened:
                break
        out[index] = (name, index if close is None else close)
    return out


def _sh_running(text: str, script, callers: tuple = ()):
    """Every command that runs, with the function-call commands it runs inside (_sh_ordered_calls): this shell's,
    each substitution's, and a `sh -c` or eval script's (a subshell and a child keep the caller's environment)."""
    tree = _shell_tree()
    for cmd, inside in _sh_ordered_calls(text, script, callers):
        yield cmd, inside
        program = _sh_program(_sh_run(text, cmd)[1])
        if program not in ("eval", "trap"):
            for nested in cmd.scripts:
                yield from _sh_running(text, nested, inside)
        words = cmd.words + cmd.data + [r.target for r in cmd.redirects] + [r.body for r in cmd.redirects if r.body]
        for word in words:
            for sub in tree.subs(word.parts):
                yield from _sh_running(text, sub.script, inside)


# Words that leave a builtin (source, .) running in this shell: env, nice, exec, timeout and the rest run a program,
# and no program is called source (`env source lib.sh` exits 127).
_SH_IN_SHELL_PREFIXES = frozenset({"builtin", "command", "time"})


def _sh_in_shell_run(text: str, cmd) -> tuple[list, list[Optional[str]]]:
    """CMD's words from its command name on, read through only NAME=value words, reserved words, builtin, command
    (not -v/-V) and time: ([], []) when anything else stands before the name."""
    tree = _shell_tree()
    words = cmd.words
    values = [_sh_value(text, word) for word in words]
    k, assigns = 0, True
    while k < len(words):
        if values[k] in tree.KEYWORDS or (assigns and tree.ASSIGNMENT.match(text, words[k].start)):
            k += 1
            continue
        if values[k] in _SH_IN_SHELL_PREFIXES:
            k += 1
            assigns = False
            while k < len(words) and values[k] in ("-p", "--"):
                k += 1
            if k < len(words) and values[k] in ("-v", "-V"):
                return [], []
            continue
        break
    return words[k:], values[k:]


def _sh_is_fixture_source(text: str, cmd) -> bool:
    """True when CMD runs `source FILE` or `. FILE` naming git-fixture.sh in this shell."""
    words, values = _sh_in_shell_run(text, cmd)
    return len(words) > 1 and values[0] in ("source", ".") and "git-fixture.sh" in _shell_tree().literal(text, words[1])


def _sh_pair(text: str, word) -> Optional[tuple[str, Optional[str]]]:
    """(NAME, value) of a NAME=value WORD by the parser's assignment position, else None."""
    head = _shell_tree().ASSIGNMENT.match(text, word.start)
    if head is None or word.start + len(head.group(0)) > word.end:
        return None
    return re.match(r"\w+", head.group(0)).group(0), _sh_unquote(text[head.end():word.end])


def _sh_prefix(text: str, cmd) -> dict:
    """The NAME=value words before the command CMD runs (or env's): bash puts them in that command's environment, a
    function's included, for that command only."""
    tree = _shell_tree()
    argv = ["X=" if tree.ASSIGNMENT.match(text, word.start) else tree.name(text, word) or "\0" for word in cmd.words]
    assigned: list = []
    tree.unwrap(argv, assigned)
    return dict(pair for entry in assigned if entry[0] < len(cmd.words) and (len(entry) < 3 or entry[2] is None)
                for pair in [_sh_pair(text, cmd.words[entry[0]])] if pair is not None)


def _sh_env_step(text: str, cmd, exported: dict, variables: dict) -> dict:
    """The environment CMD's program starts with, given what earlier commands EXPORTED: those, plus CMD's own
    NAME=value words (before the command, or env's). A command that runs nothing (`K=v`) sets shell variables, which
    reach a child only once exported; export, and declare/typeset/local with -x, export; local, declare, readonly and
    typeset without -x export nothing (#41891 review F3). EXPORTED and VARIABLES carry the state to later commands. An
    argument of any other command (`echo K=v`) is no assignment."""
    tree = _shell_tree()
    argv = ["X=" if tree.ASSIGNMENT.match(text, word.start) else tree.name(text, word) or "\0" for word in cmd.words]
    assigned: list = []
    run = tree.unwrap(argv, assigned)
    run = run if isinstance(run, list) else []  # None (runs nothing) or UNRESOLVED (cannot tell): no builtin args
    # (index, word) or (index, word, spans): spans is set only for a word of an env -S string, which is no word here.
    own = dict(pair for entry in assigned if entry[0] < len(cmd.words) and (len(entry) < 3 or entry[2] is None)
               for pair in [_sh_pair(text, cmd.words[entry[0]])] if pair is not None)
    if not run:
        for name, value in own.items():
            variables[name] = value
            if name in exported:  # an exported variable stays exported with its new value
                exported[name] = value
        return {}
    program = _sh_program([run[0]])
    if program not in _SH_ASSIGNING_BUILTINS:
        return {**exported, **own}
    exporting: Optional[bool] = program == "export"
    for word in cmd.words[len(argv) - len(run) + 1:]:
        pair = _sh_pair(text, word)
        value = _sh_value(text, word) or ""
        if pair is None and value.startswith("-"):
            if "n" in value[1:] and program == "export":
                exporting = None  # export -n: unexport
            elif "x" in value[1:] and program in ("declare", "typeset", "local"):
                exporting = True
            continue
        name, got = pair if pair is not None else (value, variables.get(value))
        if pair is not None and program != "local":
            variables[name] = got
        if exporting:
            exported[name] = got
        elif exporting is None:
            exported.pop(name, None)
        elif name in exported and program != "local" and pair is not None:
            exported[name] = got
    return {}


def _env_pairs_off(env: dict) -> bool:
    """True when ENV holds GIT_CONFIG_KEY_<n>=maintenance.auto with GIT_CONFIG_VALUE_<n> off."""
    pairs: dict[str, dict[str, Optional[str]]] = {"KEY": {}, "VALUE": {}}
    for name, value in env.items():
        match = _GIT_CONFIG_PAIR.fullmatch(name)
        if match:
            pairs[match.group(1)][match.group(2)] = value
    return _config_pairs_off(pairs)


def _sh_source_lines(text: str) -> list[int]:
    """0-based lines of each `source FILE` or `. FILE` command naming git-fixture.sh that runs in this shell (through
    builtin, command or time only). A source in a string, a comment, an echo's arguments, a here-document, a function
    nobody calls or behind env/nice/exec (no program is called source) loads nothing."""
    script = _sh_parse(text)
    if script is None:
        return []
    return [_sh_line(text, cmd) for cmd in _sh_ordered(text, script) if _sh_is_fixture_source(text, cmd)]


def _sh_git_commands(text: str, script) -> list[tuple[int, str, list[Optional[str]]]]:
    """(0-based line, subcommand, its arguments) of every git (or git_q) command anywhere in SCRIPT: substitutions,
    here-document substitutions and an eval's or trap's text included."""
    out = []
    for cmd in _shell_tree().commands(script):
        _, values = _sh_run(text, cmd)
        if _sh_program(values) not in ("git", "git_q"):
            continue
        k = 1
        while k < len(values) and (values[k] or "").startswith("-"):
            k += 2 if values[k] in _GIT_GLOBAL_TAKES else 1
        if k < len(values):
            out.append((_sh_line(text, cmd), values[k] or "", values[k + 1:]))
    return out


def _sh_git_write_lines(text: str) -> list[int]:
    """0-based lines of the shell text's writing git commands; by text when the parser cannot read it."""
    script = _sh_parse(text)
    if script is None:
        return [index for index, line in enumerate(text.splitlines()) if _SH_GIT_WRITE.search(line)]
    return sorted({line for line, verb, _ in _sh_git_commands(text, script) if verb in _GIT_WRITE_VERB_SET})


def _sh_makes_temp_dir(text: str) -> bool:
    script = _sh_parse(text)
    if script is None:
        return "mktemp" in text
    return any(_sh_program(_sh_run(text, cmd)[1]) == "mktemp" for cmd in _shell_tree().commands(script))


def _sh_maintenance_off(text: str) -> bool:
    """True when a git command that runs turns auto maintenance off: `git -c maintenance.auto=false`, `git config
    maintenance.auto false`, or runs with the pair GIT_CONFIG_KEY_<n>=maintenance.auto and GIT_CONFIG_VALUE_<n>=false
    in its environment (_sh_env_step: its own NAME=value words, env's, or exported before it runs). An echo, a string,
    a function nobody calls, a local or unexported variable, a pair set after the last git command or
    GIT_CONFIG_VALUE_<n>=true turns nothing off."""
    script = _sh_parse(text)
    if script is None:
        return False
    exported: dict = {}
    variables: dict = {}
    for cmd, callers in _sh_running(text, script):
        env = _sh_env_step(text, cmd, exported, variables)
        _, values = _sh_run(text, cmd)
        if callers and _sh_program(values) in ("git", "git_q"):
            # A function call's NAME=value words are in its body's environment (hq#9900 review F1).
            inherited: dict = {}
            for call in callers:
                inherited.update(_sh_prefix(text, call))
            env = {**exported, **inherited, **_sh_prefix(text, cmd)}
        if _sh_program(values) in ("git", "git_q") and (
                _git_argv_maintenance_off([value or "" for value in values[1:]]) or _env_pairs_off(env)):
            return True
    return False


def _config_pairs_off(pairs: dict[str, dict]) -> bool:
    """True when some GIT_CONFIG_KEY_<n> is maintenance.auto and its GIT_CONFIG_VALUE_<n> is off."""
    return any(key == "maintenance.auto" and str(pairs["VALUE"].get(n) or "").lower() in _MAINTENANCE_OFF
               for n, key in pairs["KEY"].items())


def _git_argv_maintenance_off(argv: list[str]) -> bool:
    """True when git's ARGV (no program name) sets maintenance.auto off: `-c maintenance.auto=false` or a config
    write `config [--global|--local|...] maintenance.auto false`."""
    for k, arg in enumerate(argv):
        if arg == "-c" and k + 1 < len(argv):
            key, _, value = argv[k + 1].partition("=")
            if key == "maintenance.auto" and value.lower() in _MAINTENANCE_OFF:
                return True
        if arg == "maintenance.auto" and "config" in argv[:k] and k + 1 < len(argv):
            if argv[k + 1].lower() in _MAINTENANCE_OFF:
                return True
    return False


def _py_maintenance_off(tree: object) -> bool:
    """True when Python code that runs (_PyCode) turns auto maintenance off: a git invocation (_py_git_argvs) with
    `-c maintenance.auto=false` or `config maintenance.auto false`, an env it passes on (_py_env_config_pairs) with
    GIT_CONFIG_KEY_<n>=maintenance.auto and GIT_CONFIG_VALUE_<n> off, or a string a shell runs that does one of those.
    A comment, a docstring, a print's arguments, a string nobody runs or a function nobody calls does not."""
    code = _PyCode(tree)
    if any(_git_argv_maintenance_off(argv) for argv in _py_git_argvs(tree, code)):
        return True
    if _py_env_config_off(tree, code):
        return True
    for value in _py_shell_strings(tree, code):
        if "maintenance.auto" in value and _sh_maintenance_off(value):
            return True
    return False


# Calls that run an argv list: the subprocess functions. A git wrapper is called with git's arguments.
_PY_ARGV_RUNNERS = frozenset({"run", "call", "check_call", "check_output", "Popen"})
_PY_GIT_WRAPPERS = frozenset({"git", "_git", "run_git", "git_q"})


# Functions a test framework calls by name: unittest's test*/setUp*/tearDown* and load_tests (hq#9900 review F3), pytest's test_*/setup_*/teardown_*, and
# the dunder methods Python calls itself.
_PY_FRAMEWORK_CALLED = re.compile(
    r"(?:test|setUp|tearDown|asyncSetUp|asyncTearDown|setup_|teardown_)\w*|load_tests|__\w+__")


class _PyCode:
    """What of a module runs, and what a name means where it is used.

    Runs: the module's top level, a class body where the class statement runs, and a function's body once something
    that runs names it (a call, a callback, self.NAME) or a test framework calls it by name (_PY_FRAMEWORK_CALLED). A
    function nobody calls runs nothing, so its git call, env or import counts for nothing (#41891 review F1). Names
    resolve in their lexical scope: a function's parameter or local is its own, never a module-level name of the same
    spelling (hq#9863 review F4)."""

    def __init__(self, tree: object):
        import ast

        self.scopes = (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.Lambda, ast.ClassDef)
        self.parents = {child: node for node in ast.walk(tree) for child in ast.iter_child_nodes(node)}
        self.locals: dict[object, set] = {}
        self.values: dict[object, dict[str, list[object]]] = {}
        declared: dict[object, set] = {}
        self.module = tree
        self.globals: dict[object, set] = {}
        for node in ast.walk(tree):
            if isinstance(node, ast.Name) and isinstance(node.ctx, (ast.Store, ast.Del)):
                self.locals.setdefault(self.scope(node), set()).add(node.id)
            elif isinstance(node, ast.arg):
                self.locals.setdefault(self.scope(node), set()).add(node.arg)
            elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                self.locals.setdefault(self.scope(node), set()).add(node.name)
            elif isinstance(node, (ast.Import, ast.ImportFrom)):
                self.locals.setdefault(self.scope(node), set()).update(
                    (alias.asname or alias.name).split(".")[0] for alias in node.names)
            elif isinstance(node, (ast.Global, ast.Nonlocal)):
                declared.setdefault(self.scope(node), set()).update(node.names)
                if isinstance(node, ast.Global):  # the module's NAME, never an enclosing function's (hq#9900 F2)
                    self.globals.setdefault(self.scope(node), set()).update(node.names)
            if isinstance(node, (ast.Assign, ast.AnnAssign)) and node.value is not None:
                for target in (node.targets if isinstance(node, ast.Assign) else [node.target]):
                    if isinstance(target, ast.Name):
                        scope = self.scope(target)
                        scope = tree if target.id in self.globals.get(scope, ()) else scope
                        self.values.setdefault(scope, {}).setdefault(target.id, []).append(node.value)
        for scope, names in declared.items():
            self.locals.get(scope, set()).difference_update(names)
        self.running = self._running(tree)

    def scope(self, node: object) -> object:
        """The scope NODE's names live in: its nearest enclosing function, lambda, class or the module. A definition's
        decorators, bases and defaults belong to the scope around it."""
        import ast

        child, parent = node, self.parents.get(node)
        outside = False
        while parent is not None:
            if isinstance(parent, ast.arguments) and (child in parent.defaults or child in parent.kw_defaults):
                outside = True
            elif isinstance(parent, self.scopes):
                if outside or child in getattr(parent, "decorator_list", ()) or child in getattr(parent, "bases", ()):
                    outside = False
                else:
                    return parent
            child, parent = parent, self.parents.get(parent)
        return node

    def lookup(self, name: str, node: object) -> tuple[object, list[object]]:
        """(the scope NAME means at NODE, the values assigned to it there)."""
        import ast

        scope = self.scope(node)
        inner = scope
        if name in self.globals.get(scope, ()):
            return self.module, self.values.get(self.module, {}).get(name, [])
        while not isinstance(scope, ast.Module):
            if name in self.locals.get(scope, ()) and (scope is inner or not isinstance(scope, ast.ClassDef)):
                break
            scope = self.scope(scope)
        return scope, self.values.get(scope, {}).get(name, [])

    def resolve(self, node: object) -> list[object]:
        """The values a Name NODE may hold where it is used ([] for a parameter, which only a caller fills)."""
        import ast

        return self.lookup(node.id, node)[1] if isinstance(node, ast.Name) else [node]

    def runs(self, node: object) -> bool:
        return node in self.running

    def _running(self, tree: object) -> set:
        import ast

        running: set = set()
        reached: list = []  # function definitions whose def statement runs

        def collect(root: object) -> None:
            stack = list(ast.iter_child_nodes(root)) if root is not tree else [tree]
            while stack:
                node = stack.pop()
                running.add(node)
                if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                    stack.extend(node.decorator_list)
                    stack.extend(node.args.defaults + [d for d in node.args.kw_defaults if d])
                    reached.append(node)
                    continue
                stack.extend(ast.iter_child_nodes(node))

        collect(tree)
        on: set = set()
        grew = True
        while grew:
            grew = False
            named = {n.id for n in running if isinstance(n, ast.Name)} | {
                n.attr for n in running if isinstance(n, ast.Attribute)}
            for function in list(reached):
                if function in on:
                    continue
                if function.name in named or _PY_FRAMEWORK_CALLED.fullmatch(function.name) or any(
                        "fixture" in ast.dump(d) for d in function.decorator_list):
                    on.add(function)
                    collect(function)
                    grew = True
        return running


def _py_call_operand(call: object, keywords: tuple = ("args",)) -> Optional[object]:
    """The command a subprocess call runs: its first argument, or the args= keyword (hq#9863 review F5)."""
    if call.args:
        return call.args[0]
    return next((keyword.value for keyword in call.keywords if keyword.arg in keywords), None)


def _py_git_argvs(tree: object, code: Optional[_PyCode] = None) -> list[list[str]]:
    """git's arguments (constants, "" for anything else) at each git invocation that runs (_PyCode): a subprocess call
    whose argv list (literal or args=, or a name assigned one in its scope; a *NAME of one is spliced in) starts with
    git, or a call to a git wrapper (git, run_git, or a function of the module that runs git with its *args)."""
    import ast

    code = code or _PyCode(tree)

    def argv(node: object, seen: frozenset = frozenset()) -> Optional[list[object]]:
        if isinstance(node, ast.Name):
            if node.id in seen:  # `cmd = [*cmd, "x"]` names itself
                return None
            seen = seen | {node.id}
            node = next((value for value in code.resolve(node) if isinstance(value, (ast.List, ast.Tuple))), None)
        if not isinstance(node, (ast.List, ast.Tuple)):
            return None
        out: list[object] = []
        for elt in node.elts:
            spliced = argv(elt.value, seen) if isinstance(elt, ast.Starred) and isinstance(elt.value, ast.Name) else None
            out.extend(spliced if spliced is not None else [elt])
        return out

    def constants(elts: list[object]) -> list[str]:
        return [elt.value if isinstance(elt, ast.Constant) and isinstance(elt.value, str) else "" for elt in elts]

    def runs_git(call: object) -> Optional[list[str]]:
        elts = argv(_py_call_operand(call)) if _py_call_name(call) in _PY_ARGV_RUNNERS else None
        if elts and constants(elts[:1])[0].rsplit("/", 1)[-1] == "git":
            return constants(elts[1:])
        return None

    wrappers = set(_PY_GIT_WRAPPERS)
    for function in ast.walk(tree):
        if isinstance(function, (ast.FunctionDef, ast.AsyncFunctionDef)) and function.args.vararg is not None:
            star = function.args.vararg.arg
            for call in ast.walk(function):
                if isinstance(call, ast.Call) and runs_git(call) is not None and any(
                        isinstance(elt, ast.Starred) and isinstance(elt.value, ast.Name) and elt.value.id == star
                        for elt in (argv(_py_call_operand(call)) or [])):
                    wrappers.add(function.name)
    out: list[list[str]] = []
    for call in ast.walk(tree):
        if not isinstance(call, ast.Call) or not code.runs(call):
            continue
        got = runs_git(call)
        if got is not None:
            out.append(got)
        elif _py_call_name(call) in wrappers:
            out.append(constants(call.args))
    return out


def _py_env_config_off(tree: object, code: Optional[_PyCode] = None) -> bool:
    """True when a GIT_CONFIG_KEY_<n>=maintenance.auto / GIT_CONFIG_VALUE_<n>=off pair is in an env code that runs
    (_PyCode) passes on: a dict given as env=, one assigned (in its scope) to a name given as env=, os.environ.update's,
    or subscript assignments into such a name or os.environ. A dict nobody passes sets nothing."""
    import ast

    code = code or _PyCode(tree)

    def is_environ(node: object) -> bool:
        return isinstance(node, ast.Attribute) and node.attr == "environ" and isinstance(node.value, ast.Name) and (
            node.value.id == "os")

    passed: set = set()
    dicts: list[object] = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Call) and code.runs(node):
            for keyword in node.keywords:
                if keyword.arg == "env":
                    if isinstance(keyword.value, ast.Name):
                        scope, values = code.lookup(keyword.value.id, keyword.value)
                        passed.add((scope, keyword.value.id))
                        dicts.extend(value for value in values if isinstance(value, ast.Dict))
                    elif isinstance(keyword.value, ast.Dict):
                        dicts.append(keyword.value)
            func = node.func
            if isinstance(func, ast.Attribute) and func.attr == "update" and is_environ(func.value) and node.args and (
                    isinstance(node.args[0], ast.Dict)):
                dicts.append(node.args[0])
    containers: dict = {}
    for node in ast.walk(tree):
        if isinstance(node, ast.Assign) and code.runs(node):
            for target in node.targets:
                if not isinstance(target, ast.Subscript):
                    continue
                if is_environ(target.value):
                    where = "os.environ"
                elif isinstance(target.value, ast.Name) and (
                        code.lookup(target.value.id, target.value)[0], target.value.id) in passed:
                    where = (code.lookup(target.value.id, target.value)[0], target.value.id)
                else:
                    continue
                key, value = target.slice, node.value
                if isinstance(key, ast.Constant) and isinstance(value, ast.Constant):
                    match = _GIT_CONFIG_PAIR.fullmatch(str(key.value))
                    if match:
                        pairs = containers.setdefault(where, {"KEY": {}, "VALUE": {}})
                        pairs[match.group(1)][match.group(2)] = str(value.value)
    for node in dicts:
        pairs = {"KEY": {}, "VALUE": {}}
        for key, value in zip(node.keys, node.values):
            if isinstance(key, ast.Constant) and isinstance(value, ast.Constant):
                match = _GIT_CONFIG_PAIR.fullmatch(str(key.value))
                if match:
                    pairs[match.group(1)][match.group(2)] = str(value.value)
        if _config_pairs_off(pairs):
            return True
    return any(_config_pairs_off(pairs) for pairs in containers.values())


# Calls that run their first argument as a shell command line: always, or with shell=True.
_PY_SHELL_CALLS = frozenset({"system", "getoutput", "getstatusoutput", "popen"})
_PY_SHELL_TRUE_CALLS = frozenset({"run", "call", "check_call", "check_output", "Popen"})
_SHELLS = frozenset({"sh", "bash", "zsh", "dash"})


def _py_shell_strings(tree: object, code: Optional[_PyCode] = None) -> list[str]:
    """The strings code that runs (_PyCode) hands a shell: the command of os.system/subprocess.getoutput, of a
    subprocess call with shell=True, or the script after -c in a subprocess call's argv that starts with a shell (each
    one positional or args=/cmd=/command=, direct or through a name assigned it in its scope). A docstring, a print, a
    constant or an argv list nobody runs is not one."""
    import ast

    code = code or _PyCode(tree)
    resolve = code.resolve

    def strings(node: object) -> list[str]:
        return [text for value in resolve(node) for text in _py_strings(value)]

    out: list[str] = []
    for node in ast.walk(tree):
        if not (isinstance(node, ast.Call) and code.runs(node)):
            continue
        operand = _py_call_operand(node, ("args", "cmd", "command"))
        if operand is None:
            continue
        name = _py_call_name(node)
        shell = any(keyword.arg == "shell" and isinstance(keyword.value, ast.Constant) and keyword.value.value is True
                    for keyword in node.keywords)
        if name in _PY_SHELL_CALLS or (name in _PY_SHELL_TRUE_CALLS and shell):
            out.extend(strings(operand))
        elif name in _PY_SHELL_TRUE_CALLS:
            for argv in resolve(operand):
                if not isinstance(argv, (ast.List, ast.Tuple)) or not argv.elts:
                    continue
                values = [(_py_strings(elt) or [""])[0] for elt in argv.elts]
                if values[0].rsplit("/", 1)[-1] in _SHELLS and "-c" in values[1:]:
                    at = values.index("-c", 1) + 1
                    if at < len(argv.elts):
                        out.extend(strings(argv.elts[at]))
    return out


def _maintenance_off(text: str, path_suffix: str) -> bool:
    if path_suffix == ".sh":
        return _sh_maintenance_off(text)
    if path_suffix != ".py":
        return False
    tree = _py_parse(text)
    return tree is not None and _py_maintenance_off(tree)


def detect_git_temp_repo_maintenance(
    code_lines: list[str], text: str, path_suffix: str, rel_posix: str = ""
) -> Optional[int]:
    """0-based line of the first git write in a temp-dir test with no auto-maintenance opt-out, else None. The helpers
    are the opt-out: git_fixture_init writes it into the repo it inits."""
    if rel_posix in _GIT_FIXTURE_HELPERS:
        return None
    code = "\n".join(code_lines)
    covered = _git_fixture_load_cover(text, path_suffix)
    if covered is None or _maintenance_off(text, path_suffix):
        return None
    if path_suffix == ".py":
        if not _PY_TEMP_DIR.search(code):
            return None
        if not (_PY_GIT_WRITE_STRING.search(code) or (_PY_GIT_ARGV.search(code) and _PY_GIT_WRITE_TOKEN.search(code))):
            return None
        for index, line in enumerate(code_lines):
            for pattern in (_PY_GIT_ARGV, _PY_GIT_WRITE_STRING):
                if any(not _covers(covered, index, match.start()) for match in pattern.finditer(line)):
                    return index
        return None if covered else 0
    if path_suffix == ".sh":
        if not _sh_makes_temp_dir(text):
            return None
        lines = _sh_git_write_lines(text)
        return lines[0] if lines else None
    return None


# The helpers themselves: they are what a test loads, so they cannot load themselves.
_GIT_FIXTURE_HELPERS = frozenset({"tests/git_fixture_env.py", "scripts/cmux-next/tests/lib/git-fixture.sh"})
# Calls that load a Python module by path or name: the helper is loaded when one of them names git_fixture_env.
_PY_LOADER_CALLS = frozenset(
    {"spec_from_file_location", "SourceFileLoader", "run_path", "import_module", "__import__", "load_source"}
)


def _py_strings(node: object) -> list[str]:
    import ast

    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return [node.value]
    if isinstance(node, ast.JoinedStr):
        return ["".join(value.value if isinstance(value, ast.Constant) else "X" for value in node.values)]
    return []


def _py_call_name(node: object) -> str:
    import ast

    func = node.func if isinstance(node, ast.Call) else None
    return func.id if isinstance(func, ast.Name) else func.attr if isinstance(func, ast.Attribute) else ""


def _py_loader_names(tree: object) -> frozenset:
    """The stdlib loaders, and each function the module defines that calls one (or another such function): a test's
    own `_load("git_fixture_env", path)`. A call merely named *load* (json.loads) loads no module."""
    import ast

    functions = [node for node in ast.walk(tree) if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))]
    names = set(_PY_LOADER_CALLS)
    grew = True
    while grew:
        grew = False
        for function in functions:
            if function.name not in names and any(
                    isinstance(node, ast.Call) and _py_call_name(node) in names for node in ast.walk(function)):
                names.add(function.name)
                grew = True
    return frozenset(names)


def _py_loads_git_fixture(tree: object) -> bool:
    """True when code that runs (_PyCode: not in a function nobody calls, #41891 review F1) imports git_fixture_env or
    calls a loader (_py_loader_names) whose arguments (or the names they use, followed through their assignments in
    their scope) hold a string naming it."""
    import ast

    code = _PyCode(tree)
    for node in ast.walk(tree):
        if not code.runs(node):
            continue
        if isinstance(node, ast.Import) and any(alias.name.split(".")[-1] == "git_fixture_env" for alias in node.names):
            return True
        if isinstance(node, ast.ImportFrom) and (
            (node.module or "").split(".")[-1] == "git_fixture_env"
            or any(alias.name == "git_fixture_env" for alias in node.names)
        ):
            return True
    loaders = _py_loader_names(tree)
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call) or _py_call_name(node) not in loaders or not code.runs(node):
            continue
        pending = list(node.args) + [keyword.value for keyword in node.keywords]
        seen: set[int] = set()
        while pending:
            for part in ast.walk(pending.pop()):
                if any("git_fixture_env" in value for value in _py_strings(part)):
                    return True
                if isinstance(part, ast.Name):
                    for value in code.resolve(part):
                        if id(value) not in seen:
                            seen.add(id(value))
                            pending.append(value)
    return False


# A child script's span in the file: (first line, its column, last line, the column after it), 0-based, in characters.
_Span = tuple[int, int, int, int]


def _covers(spans: Optional[list[_Span]], line: int, column: int) -> bool:
    """True when (LINE, COLUMN) is inside one of SPANS (None: the whole file loads the helper)."""
    if spans is None:
        return True
    return any((line, column) >= (a, b) and (line, column) < (c, d) for a, b, c, d in spans)


def _git_fixture_load_cover(text: str, path_suffix: str) -> Optional[list[_Span]]:
    """None when the file loads the git fixture helper as code: a Python import or loader call, a shell `source`
    or `.` command. Otherwise the spans of child scripts it runs that load the helper themselves (a Python string
    holding a loader or a source command); a git write outside them, on the same line too, runs without it. A name
    in a comment, a docstring, an echo or a here-document loads nothing (Codex F2 on cmux#41447)."""
    if path_suffix == ".sh":
        return None if _sh_source_lines(text) else []
    if path_suffix != ".py":
        return []
    import ast

    tree = _py_parse(text)
    if tree is None:
        return []
    if _py_loads_git_fixture(tree):
        return None
    docstrings = {
        id(node.body[0].value)
        for node in ast.walk(tree)
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef))
        and node.body and isinstance(node.body[0], ast.Expr)
    }
    lines = text.splitlines()

    def column(line: int, offset: int) -> int:  # ast columns count UTF-8 bytes
        source = lines[line] if line < len(lines) else ""
        return len(source.encode("utf-8")[:offset].decode("utf-8", errors="ignore"))

    covered: list[_Span] = []
    for node in ast.walk(tree):
        if id(node) in docstrings:
            continue
        for value in _py_strings(node):
            if "git_fixture_env" not in value and "git-fixture.sh" not in value:
                continue
            loads = bool(_sh_source_lines(value))
            if not loads:
                try:
                    loads = _py_loads_git_fixture(ast.parse(value))
                except (SyntaxError, ValueError):
                    loads = False
            if loads:
                first, last = node.lineno - 1, (node.end_lineno or node.lineno) - 1
                covered.append((first, column(first, node.col_offset), last,
                                column(last, node.end_col_offset or len(lines[last].encode("utf-8")))))
    return covered


# A git wrapper called with a writing verb: `git("init")`, `self.git("-C", d, "commit")`, `fixture_git(d, "init")`.
_PY_GIT_WRAPPER_WRITE = re.compile(r"""\b(?:\w*_)?git\([^\n]*['"]""" + _GIT_WRITE_VERBS + r"""['"]""")


def detect_git_write_without_fixture(code_lines: list[str], text: str, rel_posix: str) -> Optional[int]:
    """0-based line of the first writing git command in a test that never loads the fixture helper, else None."""
    in_scope = (
        rel_posix.startswith(("tests/", "tests_v2/"))
        or (rel_posix.startswith("scripts/") and "/tests/" in rel_posix)
    )
    kind = pathlib.PurePosixPath(rel_posix).suffix
    if not in_scope or kind not in (".py", ".sh") or rel_posix in _GIT_FIXTURE_HELPERS:
        return None
    covered = _git_fixture_load_cover(text, kind)
    if covered is None:
        return None
    if kind == ".py":
        # The writing verb must belong to a git call: a `git <verb>` string, an argv list naming git with the
        # verb within its next lines, or a git wrapper called with the verb (`run_git("commit", ...)`). A
        # "push" event name elsewhere in a file whose only git is `git show` is not a write. A write inside a
        # child script that loads the helper itself is covered, and only there: not the rest of its line.
        for index, line in enumerate(code_lines):
            for pattern in (_PY_GIT_WRITE_STRING, _PY_GIT_WRAPPER_WRITE):
                if any(not _covers(covered, index, match.start()) for match in pattern.finditer(line)):
                    return index
            if _PY_GIT_WRITE_TOKEN.search("\n".join(code_lines[index:index + 4])) and any(
                    not _covers(covered, index, match.start()) for match in _PY_GIT_ARGV.finditer(line)):
                return index
        return None
    lines = _sh_git_write_lines(text)
    return lines[0] if lines else None


def _makes_temp_git_repos(code: str, path_suffix: str) -> bool:
    if path_suffix != ".py" or not _PY_TEMP_DIR.search(code):
        return False
    return bool(_PY_GIT_WRITE_STRING.search(code) or (_PY_GIT_ARGV.search(code) and _PY_GIT_WRITE_TOKEN.search(code)))


# `env = {`, `self.env = dict(`, `base_env = {` at a line start, or an `env={` keyword argument.
_ENV_BUILD_START = re.compile(r"(?:^[ \t]*(?:self\.)?(\w*env\w*)[ \t]*=(?!=)[ \t]*|[(,\s]env=)(\{|dict\()", re.M | re.I)
# A whole environment, not a few extra variables: it sets PATH or HOME, or copies os.environ.
_ENV_WHOLE = re.compile(r"""['"](?:PATH|HOME)['"]\s*:|\b(?:PATH|HOME)\s*=|os\.environ\.items\(\)""")
# The mappings an env literal spreads or copies: `**NAME`, `dict(NAME`, and os.environ's copy or items.
_ENV_SPREAD = re.compile(r"\*\*\s*([A-Za-z_][\w.]*)|^dict\(\s*([A-Za-z_][\w.]*)")
_ENV_COPIES_ENVIRON = re.compile(r"os\.environ\.(?:copy|items)\(\)")
# Calls that return an environment carrying the opt-out (tests/git_fixture_env.py).
_ENV_FIXTURE_CALLS = frozenset({"fixture_env", "write_env", "without_auto_maintenance"})


@lru_cache(maxsize=8)
def _py_parse(code: str):
    """CODE's module AST, or None when it does not parse; no SyntaxWarning for a test's odd escapes."""
    import ast
    import warnings

    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        try:
            return ast.parse(code)
        except (SyntaxError, ValueError, RecursionError):
            return None


def _env_inherits(expr: str, code: str) -> bool:
    """True when the env literal EXPR copies os.environ or a mapping that does: a spread name is followed through
    the module's assignments to it (`self.env = {**os.environ, ...}` for `**h.env`), never judged by its name, so
    `**payload_env` is a few extra variables, not the parent's environment."""
    if _ENV_COPIES_ENVIRON.search(expr):
        return True
    import ast

    tree = _py_parse(code)
    assigned: dict[str, list[object]] = {}
    for node in ast.walk(tree) if tree is not None else ():
        if isinstance(node, (ast.Assign, ast.AnnAssign)) and node.value is not None:
            for target in node.targets if isinstance(node, ast.Assign) else [node.target]:
                ident = target.id if isinstance(target, ast.Name) else target.attr if isinstance(target, ast.Attribute) else None
                if ident:
                    assigned.setdefault(ident, []).append(node.value)

    def name_inherits(name: str, seen: set[str]) -> bool:
        if name in ("os.environ", "environ"):
            return True
        ident = name.rsplit(".", 1)[-1]
        if ident in seen:
            return False
        seen.add(ident)
        return any(value_inherits(value, seen) for value in assigned.get(ident, []))

    def value_inherits(value: object, seen: set[str]) -> bool:
        for node in ast.walk(value):
            if isinstance(node, ast.Attribute) and node.attr == "environ" and isinstance(node.value, ast.Name) and (
                    node.value.id == "os"):
                return True
            if isinstance(node, ast.Call) and _py_call_name(node) in _ENV_FIXTURE_CALLS:
                return True
            if isinstance(node, (ast.Name, ast.Attribute)) and not isinstance(getattr(node, "ctx", None), ast.Store):
                if name_inherits(ast.unparse(node), seen):
                    return True
        return False

    return any(name_inherits(match.group(1) or match.group(2), set()) for match in _ENV_SPREAD.finditer(expr.strip()))


_ENV_DROPS_GIT = re.compile(r"""startswith\(\s*\(?[^)]*['"]GIT_?['"]""")
_ENV_OPTED_OUT = re.compile(r"\b(?:fixture_env|without_auto_maintenance)\(")


def _balanced_span(code: str, start: int) -> str:
    depth = 0
    for index in range(start, len(code)):
        char = code[index]
        if char in "([{":
            depth += 1
        elif char in ")]}":
            depth -= 1
            if depth == 0:
                return code[start:index + 1]
    return code[start:]


def detect_git_fixture_env_dropped(code_lines: list[str], path_suffix: str, text: str = "") -> list[int]:
    """0-based lines where a temp-git-repo Python test builds a child env that loses the auto-maintenance opt-out.
    A spread is resolved through the module's own assignments (TEXT, the file as written: the comment-stripped view
    can cut a string at its '#')."""
    code = "\n".join(code_lines)
    source = text or code
    if not _makes_temp_git_repos(code, path_suffix):
        return []
    hits: list[int] = []
    for match in _ENV_BUILD_START.finditer(code):
        line_start = code.rfind("\n", 0, match.start()) + 1
        before = code[line_start:match.start()]
        if before.count('"') % 2 or before.count("'") % 2:
            continue  # inside a string literal (test data), not code
        expr = _balanced_span(code, match.start(2))
        if not _ENV_WHOLE.search(expr):
            continue
        if not _ENV_DROPS_GIT.search(expr) and _env_inherits(expr, source):
            continue
        target = match.group(1)
        if target and re.search(r"\b(?:fixture_env|without_auto_maintenance)\(\s*(?:self\.)?" + re.escape(target) + r"\s*\)", code):
            continue
        hits.append(code.count("\n", 0, match.start(2)))
    return hits


def _py_helper_repo_call_lines(code: str) -> Optional[set[int]]:
    """0-based lines with a call to a helper that makes a managed repo (init_repo, clone_repo, ...), by the callee's
    exact name; None when the code does not parse. Its name in a string or a print is no call."""
    import ast

    tree = _py_parse(code)
    if tree is None:
        return None
    names = {"init_repo", "clone_repo", "git_fixture_init", "git_fixture_clone"}
    return {line - 1 for node in ast.walk(tree) if isinstance(node, ast.Call) and _py_call_name(node) in names
            for line in range(node.lineno, (node.end_lineno or node.lineno) + 1)}


_HELPER_REPO_CALL = re.compile(r"\b(?:init_repo|clone_repo|git_fixture_init|git_fixture_clone)\b")
_PY_BARE_TOKENS = (
    (re.compile(r"""['"]init['"]"""), re.compile(r"""['"]--bare['"]""")),
    (re.compile(r"""['"]clone['"]"""), re.compile(r"""['"]--(?:bare|mirror)['"]""")),
)
_PY_BARE_STRING = re.compile(r"""['"]git\s[^'"\n]*\b(?:init|clone)\b[^'"\n]*--(?:bare|mirror)\b""")
_SH_BARE = re.compile(r"(?:^|[\s;&|(`])(?:git|git_q)\s[^#\n]*\b(?:init|clone)\b[^#\n]*\s--(?:bare|mirror)\b")


def detect_git_bare_repo_unmanaged(code_lines: list[str], path_suffix: str, text: str = "") -> list[int]:
    """0-based lines that make a bare repository without git_fixture_env.init_repo/clone_repo (or the shell pair).
    Shell is read as commands: a git init/clone with --bare or --mirror, not the words in an echo or a string."""
    if path_suffix == ".sh":
        text = text or "\n".join(code_lines)
        script = _sh_parse(text)
        if script is not None:
            return sorted({line for line, verb, args in _sh_git_commands(text, script)
                           if verb in ("init", "clone") and {"--bare", "--mirror"} & set(args)})
    hits: list[int] = []
    # A Python file that does not parse has no helper call it can show (fail closed).
    helper_lines = (_py_helper_repo_call_lines(text or "\n".join(code_lines)) or set()) if path_suffix == ".py" else None
    for index, line in enumerate(code_lines):
        if index in helper_lines if helper_lines is not None else _HELPER_REPO_CALL.search(line):
            continue
        if path_suffix == ".py":
            # An argv list may wrap after the subcommand: look at the next line too while the call is open.
            wraps = line.count("(") + line.count("[") > line.count(")") + line.count("]")
            window = line + " " + (code_lines[index + 1] if wraps and index + 1 < len(code_lines) else "")
            if _PY_BARE_STRING.search(line) or any(
                verb.search(line) and flag.search(window) for verb, flag in _PY_BARE_TOKENS
            ):
                hits.append(index)
        elif path_suffix == ".sh" and _SH_BARE.search(line):
            hits.append(index)
    return hits



_SH_QUOTED = re.compile(r"'[^']*'|\"(?:\\.|[^\"\\])*\"")
_EXIT_SIGNALS = frozenset({"EXIT", "SIGEXIT", "0"})
# Builtins whose NAME=value arguments set a variable in this shell.
_SH_ASSIGNING_BUILTINS = frozenset({"local", "export", "readonly", "declare", "typeset"})


def _sh_exit_trap(text: str, cmd) -> Optional[tuple[str, object]]:
    """("trap", action word) when CMD sets the EXIT trap (the word is None for `trap - EXIT`, which resets it);
    ("fixture", action word) for git_fixture_trap_exit; None otherwise. `trap -p` and `trap -l` set nothing."""
    words, values = _sh_run(text, cmd)
    program = _sh_program(values)
    if program == "git_fixture_trap_exit":
        return ("fixture", words[1]) if len(words) > 1 else None
    if program != "trap":
        return None
    k = 1
    ended = k < len(values) and values[k] == "--"
    k += ended
    if k >= len(values) or not any((value or "").upper() in _EXIT_SIGNALS for value in values[k + 1:]):
        return None
    first = values[k]
    if first == "-":
        return ("trap", None)
    if first is not None and first.startswith("-") and not ended:
        return None
    return ("trap", words[k])


def detect_git_fixture_exit_trap(code_lines: list[str], path_suffix: str, text: str = "") -> list[int]:
    """0-based lines that set (or reset) the EXIT trap after the file sources lib/git-fixture.sh (it replaces the
    helper's), in command order: a trap after the source on the source's own line counts. Sourcing is a `source`/`.`
    command, not the name in an echo, a string or a here-document."""
    if path_suffix != ".sh":
        return []
    text = text or "\n".join(code_lines)
    script = _sh_parse(text)
    if script is None:
        return [0] if "git-fixture.sh" in text and "trap" in text else []
    hits: list[int] = []
    sourced = False
    for cmd in _sh_ordered(text, script):
        if not sourced:
            sourced = _sh_is_fixture_source(text, cmd)
            continue
        trap = _sh_exit_trap(text, cmd)
        if trap and trap[0] == "trap":
            hits.append(_sh_line(text, cmd))
    return sorted(set(hits))


_EXIT_TRAP_SCOPE = "scripts/cmux-next/tests/"
_SH_VARIABLE_ONLY = re.compile(r"\$\{?(\w+)\}?")
# A value that is a caller's argument passed on (the helper's own `trap` wrapper): checked where it is written.
_SH_FORWARDED = re.compile(r"\$\{?(?:[0-9]|@|\*)\}?")
_UNRESOLVED = object()
_FORWARDED = object()
# Puts a saved status back as $?: a subshell exit, or a call/return that hands the status back.
_TRAP_STATUS_RESTORE = re.compile(r"\(\s*exit\b|^\s*return\s+\S|^\s*\w*(?:return|status)\w*\s+[\"']?\$")
_TRAP_RERAISE = re.compile(r"\(\s*exit\b|^\s*(?:exit|return)\b")
_TRAP_ERREXIT_OFF = re.compile(r"^\s*set\s+\+[a-zA-Z]*e")
# A step that cleans up: removes files, stops a process, removes a worktree, or runs the caller's/a cleanup action.
_TRAP_CLEANUP = re.compile(r"\b(?:rm|rmdir|p?kill|umount|eval)\b|worktree\s+remove|\w*(?:cleanup|remove|teardown)\w*")


def _trap_statements(action: str) -> list[str]:
    """The action's top-level statements, split on ; and newlines outside quotes."""
    flat = _SH_QUOTED.sub(lambda m: m.group(0).replace(";", ",").replace("\n", " "), action)
    return [part.strip() for part in re.split(r"[;\n]", flat) if part.strip()]


def _trap_action_problem(action: str) -> bool:
    """True when the action restores the status with errexit possibly on, or cleans up after re-raising."""
    errexit_off = False
    raised = False
    for statement in _trap_statements(action):
        if _TRAP_ERREXIT_OFF.search(statement):
            errexit_off = True
        if raised and _TRAP_CLEANUP.search(statement):
            return True
        if _TRAP_STATUS_RESTORE.search(statement) and not errexit_off:
            return True
        if _TRAP_RERAISE.search(statement):
            raised = True
    return False


def _sh_record_assignments(text: str, cmd, assigned: dict[str, object]) -> None:
    """Put each variable CMD sets in this shell on ASSIGNED: a command of NAME=value words alone, or local/export/
    readonly/declare/typeset's NAME=value arguments. A value is its text after quote removal, _FORWARDED for a
    caller's argument, _UNRESOLVED when a command substitution is in it."""
    tree = _shell_tree()
    if cmd.words and all(tree.ASSIGNMENT.match(text, word.start) for word in cmd.words):
        targets = cmd.words
    else:
        words, values = _sh_run(text, cmd)
        if _sh_program(values) not in _SH_ASSIGNING_BUILTINS:
            return
        targets = [word for word in words[1:] if tree.ASSIGNMENT.match(text, word.start)]
    for word in targets:
        head = tree.ASSIGNMENT.match(text, word.start)
        name = re.match(r"\w+", head.group(0)).group(0)
        raw = text[head.end():word.end]
        if any(sub.start >= head.end() for sub in tree.subs(word.parts)):
            assigned[name] = _UNRESOLVED
        elif _SH_FORWARDED.fullmatch(raw.strip('"')):
            assigned[name] = _FORWARDED
        else:
            got = _sh_unquote(raw)
            assigned[name] = _UNRESOLVED if got is None else got


def _sh_functions(text: str, script) -> dict[str, object]:
    """Each function the script defines (`NAME() { ...; }`, `function NAME { ...; }`) and its body's text;
    _UNRESOLVED for a body that is not a { } group."""
    commands = script.commands
    out: dict[str, object] = {}
    for index, cmd in enumerate(commands):
        values = [_sh_value(text, word) for word in cmd.words]
        if len(values) == 1 and re.match(r"[ \t]*\([ \t]*\)", text[cmd.words[0].end:]):
            name = values[0]
        elif len(values) == 2 and values[0] == "function":
            name = values[1]
        else:
            continue
        if name:
            out[name] = _sh_function_body(text, commands, index + 1)
    return out


def _sh_function_body(text: str, commands: list, start: int) -> object:
    """The text inside the { } group that starts at COMMANDS[START] (a { or } counts only where a command starts)."""
    depth, opened = 0, None
    for cmd in commands[start:]:
        for word in cmd.words:
            raw = text[word.start:word.end]
            if raw == "{":
                opened = word.end if opened is None else opened
                depth += 1
            elif raw == "}" and opened is not None:
                depth -= 1
                if depth == 0:
                    return text[opened:word.start]
            else:
                break
        if opened is None:
            return _UNRESOLVED
    return _UNRESOLVED


def _sh_inline_functions(action: str, functions: dict[str, object]) -> object:
    """ACTION with each of its commands that calls a function of the file replaced by that function's body."""
    script = _sh_parse(action) if functions else None
    if script is None:
        return action
    for cmd in reversed(script.commands):
        if not cmd.words:
            continue
        body = functions.get(_sh_program(_sh_run(action, cmd)[1]))
        if body is _UNRESOLVED:
            return _UNRESOLVED
        if isinstance(body, str):
            action = action[:cmd.words[0].start] + _sh_function_returns(body) + action[cmd.words[-1].end:]
    return action


def _sh_function_returns(body: str) -> str:
    """A function BODY to inline into a trap action: its `return N` leaves only the function, so it sets $? (a status
    restore, which errexit turns fatal) without ending the trap; it reads as a call `_function_return N`, not as the
    trap's own re-raise. An `exit` still ends the shell."""
    script = _sh_parse(body)
    if script is None:
        return body
    tree = _shell_tree()
    starts = []
    for cmd in tree.commands(script):
        for word in cmd.words:
            value = _sh_value(body, word)
            if value in tree.KEYWORDS:
                continue
            if value == "return":
                starts.append(word.start)
            break
    for start in sorted(starts, reverse=True):
        body = body[:start] + "_function_" + body[start:]
    return body


def _sh_action(value: str, assigned: dict[str, object], functions: dict[str, object], depth: int = 0) -> object:
    """The text an action VALUE runs: a variable's value (followed through further variables), with each function it
    calls inlined; _FORWARDED for a caller's argument, _UNRESOLVED when the rule cannot know it."""
    if _SH_FORWARDED.fullmatch(value):
        return _FORWARDED
    variable = _SH_VARIABLE_ONLY.fullmatch(value)
    if variable:
        got = assigned.get(variable.group(1), _UNRESOLVED)
        return _sh_action(got, assigned, functions, depth + 1) if isinstance(got, str) and depth < 8 else got
    return _sh_inline_functions(value, functions)


def detect_exit_trap_reraise_order(code_lines: list[str], rel_posix: str, text: str = "") -> list[int]:
    """0-based lines of EXIT traps under scripts/cmux-next/tests whose action re-raises before (or instead of) cleanup,
    or whose action the rule cannot resolve (it fails closed: Codex F1 on cmux#41677). Commands are read in the order
    bash runs them (shell_tree): an expansion in the trap's word ("$a") takes the value assigned before the trap,
    one left for exit time ('$a') the last one; a function name in any quoting, or through a variable, is its body."""
    if not rel_posix.startswith(_EXIT_TRAP_SCOPE) or not rel_posix.endswith(".sh"):
        return []
    text = text or "\n".join(code_lines)
    script = _sh_parse(text)
    if script is None:
        return [0]
    tree = _shell_tree()
    functions = _sh_functions(text, script)
    assigned: dict[str, object] = {}
    traps: list[tuple[int, object, Optional[dict]]] = []
    for cmd in _sh_ordered(text, script):
        _sh_record_assignments(text, cmd, assigned)
        trap = _sh_exit_trap(text, cmd)
        if trap is None or trap[1] is None:
            continue
        word = trap[1]
        now = dict(assigned) if any(isinstance(part, tree.Param) for part in word.parts) else None
        traps.append((_sh_line(text, cmd), word, now))
    hits: list[int] = []
    for line, word, now in traps:
        value = _sh_value(text, word)
        action = _UNRESOLVED if value is None else _sh_action(value, assigned if now is None else now, functions)
        if action is _UNRESOLVED or (isinstance(action, str) and _trap_action_problem(action)):
            hits.append(line)
    return sorted(set(hits))


# A temp base (no word, $, /, . or } before it, so "$TMP/build/tmp/x" is not one) and then a literal name.
_TMP_BASE_SH = r"""(?<![\w$/.}-])(?:/tmp|/var/tmp|\$TMPDIR|\$\{TMPDIR\}|\$\{TMPDIR:-/tmp/?\})/[\w.$"{-]"""
_SH_TMP_ASSIGN = re.compile(r"""^\s*(?:export\s+|local\s+|readonly\s+|declare\s+(?:-\w+\s+)?)?\w+=["']?""" + _TMP_BASE_SH)
_SH_TMP_SINK = re.compile(r"""(?:>>?|\b(?:mkdir|touch|cp|mv|ln|tee|install|rm)\b[^|;&]*?)\s*["']?""" + _TMP_BASE_SH)
_PY_TMP_LITERAL = r"""[rfb]?['"]/(?:var/)?tmp/[\w.{-][^'"]*['"]"""
_PY_TMP_SINK = re.compile(
    r"""(?:\bopen\(|\bPath\(|os\.makedirs\(|os\.mkdir\(|shutil\.\w+\(|os\.symlink\(|os\.replace\(|os\.rename\()\s*"""
    + _PY_TMP_LITERAL
)
_PY_GETTEMPDIR_JOIN = re.compile(
    r"""gettempdir\(\)\s*(?:\)\s*)?(?:,\s*[rf]?['"]|/\s*[rf]?['"]|\+\s*[rf]?['"]/)|\{[\w.]*gettempdir\(\)\}/"""
)


def _predictable_tmp_scope(rel_posix: str) -> Optional[str]:
    """'.py' or '.sh' when rel_posix is a test or hook helper this rule covers, else None."""
    suffix = pathlib.PurePosixPath(rel_posix).suffix
    in_scope = (
        rel_posix.startswith("tests/")
        or (rel_posix.startswith("scripts/") and "/tests/" in rel_posix)
        or rel_posix.startswith(GIT_HOOKS_ROOT + "/")
    )
    if not in_scope:
        return None
    if suffix == ".py":
        return ".py"
    if suffix in (".sh", ".bash") or (suffix == "" and rel_posix.startswith(GIT_HOOKS_ROOT + "/")):
        return ".sh"
    return None


def detect_predictable_tmp_path(raw_lines: list[str], rel_posix: str) -> list[int]:
    """0-based lines that write to, assign or join a fixed name under a shared temp folder (not via mktemp)."""
    kind = _predictable_tmp_scope(rel_posix)
    if kind is None:
        return []
    hits: list[int] = []
    for index, raw in enumerate(raw_lines):
        # A hook helper has no suffix, so strip its comments as shell here rather than trusting code_lines.
        code = _strip_comment(raw, kind)
        if not code.strip() or "mktemp" in raw:
            continue
        if kind == ".py":
            found = _PY_TMP_SINK.search(code) or _PY_GETTEMPDIR_JOIN.search(code)
        else:
            found = _SH_TMP_ASSIGN.search(code) or _SH_TMP_SINK.search(code)
        if found:
            hits.append(index)
    return hits

_MISSING_MODULE = re.compile(r"ModuleNotFoundError: No module named '([\w.]+)'")
_ISOLATED_LOAD = (
    "import runpy, sys; "
    "runpy.run_path(sys.argv[1], run_name='__isolated_import_check__')"
)


def isolated_import_finding(repo_root: pathlib.Path, rel_posix: str) -> Optional[Finding]:
    """Load one Python test the way `python3 -I` runs it (no script folder on sys.path), without running tests.

    Only a missing module that exists beside the test or in tests/ counts: that is the -I failure
    (cmux#40871, test_cmux_next_compile_trailer.py). A missing third-party package is not this check's business.
    """
    import subprocess

    path = repo_root / rel_posix
    try:
        result = subprocess.run(
            [sys.executable, "-I", "-c", _ISOLATED_LOAD, str(path)],
            cwd=repo_root, capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL,
        )
    except subprocess.TimeoutExpired:
        return None
    if result.returncode == 0:
        return None
    missing = _MISSING_MODULE.search(result.stderr)
    if not missing:
        return None
    top = missing.group(1).split(".")[0]
    local = any((folder / f"{top}.py").is_file() or (folder / top / "__init__.py").is_file()
                for folder in (path.parent, repo_root / "tests"))
    if not local:
        return None
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    import_line = re.compile(r"^\s*(?:import|from)\s+" + re.escape(top) + r"\b")
    line_no = next((i + 1 for i, line in enumerate(lines) if import_line.search(line)), 1)
    return Finding(rel_posix, line_no, RULE_ISOLATED_IMPORT,
                   f"python3 -I {rel_posix}: No module named '{missing.group(1)}' (load it by path)")


def refresh_base(root, ref: str) -> str:
    """Fetch REF (origin/feat-cmux-next) before this branch's own change is measured from where HEAD meets it: a clone's
    copy older than a base the branch merged counts that base's files as the branch's own. One shared fetch
    (scripts/cmux-next/push_range.py refresh_base, the pre-push gate's); a failed fetch is said on stderr."""
    import importlib.util
    push_range = pathlib.Path(__file__).resolve().parent / "cmux-next" / "push_range.py"
    spec = importlib.util.spec_from_file_location("cmux_next_push_range_fresh", push_range)
    module = sys.modules.get(spec.name)
    if module is None:
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
    note = module.refresh_base(pathlib.Path(root), ref)
    if note:
        print(f"check-test-determinism: {note.lstrip('; ')}", file=sys.stderr)
    return note


def _changed_python_tests(repo_root: pathlib.Path) -> Optional[list[str]]:
    """Python test files changed against the base branch, or None when history to diff against is missing."""
    import os
    import subprocess

    def git(*args: str) -> Optional[str]:
        result = subprocess.run(["git", "-C", str(repo_root), *args], capture_output=True, text=True)
        return result.stdout if result.returncode == 0 else None

    bases = [f"origin/{os.environ['GITHUB_BASE_REF']}"] if os.environ.get("GITHUB_BASE_REF") else []
    bases += ["origin/feat-cmux-next", "origin/main"]
    for base in bases:
        refresh_base(repo_root, base)
        merge_base = git("merge-base", "HEAD", base)
        if merge_base:
            names = git("diff", "--name-only", "--diff-filter=AMR", merge_base.strip(), "HEAD") or ""
            return [name for name in names.split() if name.endswith(".py")]
    return None



def collect_predictable_tmp_extra_findings(repo_root: pathlib.Path) -> list[Finding]:
    """predictable-tmp-path over scripts/**/tests (but GIT_FIXTURE_ONLY_ROOTS, already scanned) and the git hooks."""
    findings: list[Finding] = []
    folders = sorted(path for path in repo_root.glob(PREDICTABLE_TMP_EXTRA_GLOB) if path.is_dir())
    folders.append(repo_root / GIT_HOOKS_ROOT)
    skip = {repo_root / root for root in GIT_FIXTURE_ONLY_ROOTS}
    for folder in folders:
        if folder in skip or any(parent in skip for parent in folder.parents) or not folder.is_dir():
            continue
        for path in sorted(p for p in folder.rglob("*") if p.is_file()):
            rel_posix = path.relative_to(repo_root).as_posix()
            if is_ignored_path(rel_posix) or _predictable_tmp_scope(rel_posix) is None:
                continue
            text = path.read_text(encoding="utf-8", errors="replace")
            findings += [f for f in scan_text(rel_posix, text)
                         if f.rule in (RULE_PREDICTABLE_TMP_PATH, RULE_GIT_WRITE_WITHOUT_FIXTURE)]
    return findings

def collect_isolated_import_findings(repo_root: pathlib.Path, roots: Iterable[str]) -> list[Finding]:
    """isolated-import over each changed Python test (when the history allows) and each that loads git_fixture_env."""
    from concurrent.futures import ThreadPoolExecutor

    candidates: set[str] = set()
    changed = _changed_python_tests(repo_root)
    for root in roots:
        root_path = repo_root / root
        if not root_path.is_dir():
            continue
        for path in root_path.rglob("*.py"):
            rel_posix = path.relative_to(repo_root).as_posix()
            if is_ignored_path(rel_posix) or not _looks_like_test_file(rel_posix, root):
                continue
            if changed is not None and rel_posix in changed:
                candidates.add(rel_posix)
            elif "git_fixture_env" in path.read_text(encoding="utf-8", errors="replace"):
                candidates.add(rel_posix)
    with ThreadPoolExecutor(max_workers=8) as pool:
        results = list(pool.map(lambda rel: isolated_import_finding(repo_root, rel), sorted(candidates)))
    return [finding for finding in results if finding is not None]


# ---------------------------------------------------------------------------
# File scanning
# ---------------------------------------------------------------------------


def is_ignored_path(rel_posix: str) -> bool:
    normalized = "/" + rel_posix.lstrip("/")
    return any(part in normalized for part in IGNORED_PATH_PARTS)


def _looks_like_test_file(rel_posix: str, root: str) -> bool:
    suffix = pathlib.PurePosixPath(rel_posix).suffix
    if suffix not in SCANNED_SUFFIXES:
        return False
    # A Rust tree holds only Rust tests for this gate; a Rust file elsewhere follows its root's rules.
    if root in RUST_ROOTS or any(rel_posix.startswith(r + "/") for r in RUST_ROOTS):
        return suffix == ".rs"
    # Under Packages/ and cmux-next-ios/, only scan files inside a Tests path segment.
    if root in TESTS_SEGMENT_ROOTS and "/Tests/" not in ("/" + rel_posix):
        return False
    return True


def _logical_network_chunks(
    source: str,
    path_suffix: str = "",
) -> list[tuple[int, str]]:
    """Group continuations for network calls without inheriting outer test scopes."""
    if not source:
        return []

    executable = _executable_code_positions(source, path_suffix)
    chunks: list[tuple[int, str]] = []
    start = 0
    start_line = 1
    physical_line_start = 0
    current_line = 1
    paren_depth = 0
    bracket_depth = 0
    network_context = False

    for index, character in enumerate(source):
        if executable[index]:
            if character == "(":
                paren_depth += 1
            elif character == ")":
                paren_depth = max(0, paren_depth - 1)
            elif character == "[":
                bracket_depth += 1
            elif character == "]":
                bracket_depth = max(0, bracket_depth - 1)

        if character != "\n":
            continue

        physical_line = source[physical_line_start:index]
        network_context = network_context or any(
            pattern.search(physical_line)
            for pattern in (
                _NETWORK_VERB,
                _SHELL_CALL_LAUNCHER,
                _ARGV_CALL_LAUNCHER,
                _SHELL_COMMAND_LAUNCHER,
                _SHELL_EVAL_LAUNCHER,
            )
        )
        previous = index - 1
        while previous >= start and source[previous] in " \t":
            previous -= 1
        line_continues = (
            previous >= start
            and source[previous] == "\\"
            and executable[previous]
        )
        next_code = index + 1
        while next_code < len(source) and source[next_code] in " \t\r":
            next_code += 1
        fluent_continuation = (
            network_context
            and next_code < len(source)
            and source[next_code] == "."
            and executable[next_code]
        )
        should_split = (
            executable[index]
            and not line_continues
            and not fluent_continuation
            and (
                not network_context
                or (paren_depth == 0 and bracket_depth == 0)
            )
        )
        if should_split:
            chunks.append((start_line, source[start:index]))
            start = index + 1
            start_line = current_line + 1
            paren_depth = 0
            bracket_depth = 0
            network_context = False
        physical_line_start = index + 1
        current_line += 1

    chunks.append((start_line, source[start:]))
    return chunks


# ---------------------------------------------------------------------------
# The function a finding sits in (the allowlist's key)
# ---------------------------------------------------------------------------

MODULE_SCOPE = "<module>"
# The name of every line from a slash the lexer could not read as a regex literal or a division to the file's end:
# the braces after it may be miscounted, so no function is named (the finding fails --strict as unresolved).
UNRESOLVED_SCOPE_PREFIX = "<unresolved"

_PY_SCOPE = re.compile(r"^(\s*)(?:async\s+def|def|class)\s+(\w+)")
_SWIFT_DECLARATION = re.compile(
    r"\bfunc\s+([^\s(<]+)"
    r"|(?<![.\w])(init|deinit)\b"
    r"|\b(?:class|struct|enum|extension|actor|protocol)\s+([\w.]+)"
    r"|\b(?:static\s+)?var\s+(\w+)\s*:[^=]*$"
)
_JS_DECLARATION = re.compile(
    r"\bfunction\s*\*?\s*([\w$]+)"
    r"|\bclass\s+([\w$]+)"
    r"|\b(?:const|let|var)\s+([\w$]+)\s*(?::[^=]+)?=\s*(?:async\s+)?(?:function\b|\([^;]*?\)\s*(?::[^=;]+)?=>|[\w$]+\s*=>)"
    r"|(?:^|\n)\s*(?:(?:public|private|protected|static|async|override|readonly|get|set)\s+)*"
    r"(?!(?:if|for|while|switch|catch|function|return|with|else|do|try|finally)\b)([\w$]+)\s*\([^;]*\)\s*(?::[^{;=]+)?\s*$"
)
_JS_TEST_CALL = re.compile(
    r"\b(?:it|test|describe|suite|bench)(?:\.(?:only|skip|todo|concurrent|serial|sequential|fails))*\s*\(\s*(?=[\"'`])"
)
_SHELL_DECLARATION = re.compile(r"^\s*(?:function\s+)?([\w.:-]+)\s*\(\)\s*$|^\s*function\s+([\w.:-]+)\s*$")
_HEADER_LIMIT = 2000


def _block_name(header: str, masked: str, path_suffix: str) -> Optional[str]:
    """The name a block opened after HEADER declares (a function, a type, a JS test's title), or None."""
    if path_suffix == ".swift":
        pattern = _SWIFT_DECLARATION
    elif path_suffix in _JAVASCRIPT_SUFFIXES:
        pattern = _JS_DECLARATION
    else:
        pattern = _SHELL_DECLARATION
    best: Optional[tuple[int, str]] = None
    for match in pattern.finditer(masked.rstrip()):
        name = next((group for group in match.groups() if group), None)
        if name:
            best = (match.start(), name)
    if path_suffix in _JAVASCRIPT_SUFFIXES:
        for match in _JS_TEST_CALL.finditer(masked):
            if best is None or match.start() >= best[0]:
                quote_at = match.end()
                quote = header[quote_at]
                close = quote_at + 1
                while close < len(header) and header[close] != quote:
                    close += 2 if header[close] == "\\" else 1
                title = " ".join(header[quote_at + 1:close].split())
                best = (match.start(), title)
    if best is None:
        return None
    return best[1].replace("\t", " ") or None


def _python_line_functions(text: str) -> list[str]:
    """Python by its syntax tree when it parses, else by indentation over the lexer's lines: a line that starts
    inside a string ends no scope, and a `def` in a string or a comment opens none."""
    import ast

    line_count = len(text.splitlines())
    try:
        tree = ast.parse(text)
    except (SyntaxError, ValueError):
        tree = None
    if tree is not None:
        names = [MODULE_SCOPE] * line_count

        def visit(node: "ast.AST", prefix: str) -> None:
            for child in ast.iter_child_nodes(node):
                if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                    qualified = f"{prefix}.{child.name}" if prefix else child.name
                    first = min([child.lineno, *(d.lineno for d in child.decorator_list)])
                    for line in range(first, (child.end_lineno or child.lineno) + 1):
                        if line <= len(names):
                            names[line - 1] = qualified
                    visit(child, qualified)
                else:
                    visit(child, prefix)

        visit(tree, "")
        return names
    names = []
    stack: list[tuple[int, str]] = []
    for lexed in _masked_lines(text, ".py"):
        if lexed.masked.strip() and not lexed.in_literal:
            indent = len(lexed.text) - len(lexed.text.lstrip())
            while stack and indent <= stack[-1][0]:
                stack.pop()
            scope = _PY_SCOPE.match(lexed.masked)
            if scope:
                stack.append((indent, scope.group(2)))
        names.append(".".join(name for _, name in stack) or MODULE_SCOPE)
    return names


def _brace_line_functions(text: str, path_suffix: str) -> list[str]:
    """Swift, JavaScript/TypeScript and shell by the braces of executable code (the lexer's marks): a brace in a
    string, a template, a regex literal or a comment opens and closes nothing."""
    names: list[str] = []
    stack: list[Optional[str]] = []
    header = ""
    masked_header = ""

    def qualified() -> str:
        return ".".join(name for name in stack if name) or MODULE_SCOPE

    unresolved = _whole_text_positions(text, path_suffix)[2]
    unresolved_line = unresolved_name = None
    if unresolved:
        before = text[: unresolved[0]].splitlines(keepends=True)
        partial = bool(before) and before[-1] == before[-1].rstrip("\r\n\x0b\x0c\x1c\x1d\x1e\x85\u2028\u2029")
        unresolved_line = len(before) if partial else len(before) + 1
        column = len(before[-1]) + 1 if partial else 1
        unresolved_name = (
            f"{UNRESOLVED_SCOPE_PREFIX}: "
            f"{'JSX tag or comparison' if text[unresolved[0]] == '<' else 'regex literal or division'} "
            f"at {unresolved_line}:{column}>"
        )

    for line_number, lexed in enumerate(_masked_lines(text, path_suffix), start=1):
        if unresolved_name is not None and line_number >= unresolved_line:
            names.append(unresolved_name)
            continue
        line, masked = lexed.text, lexed.masked
        deepest = qualified()
        deepest_depth = len(stack)
        start = 0
        for index, character in lexed.marks:
            header += line[start:index]
            masked_header += masked[start:index]
            start = index + 1
            if character == "{":
                stack.append(_block_name(header, masked_header, path_suffix))
                if len(stack) > deepest_depth:
                    deepest, deepest_depth = qualified(), len(stack)
            elif character == "}" and stack:
                stack.pop()
            header = masked_header = ""
        header = (header + line[start:] + "\n")[-_HEADER_LIMIT:]
        masked_header = (masked_header + masked[start:] + "\n")[-_HEADER_LIMIT:]
        names.append(deepest)
    return names


def line_functions(text: str, path_suffix: str) -> list[str]:
    """For each line of TEXT (`str.splitlines`), the qualified name of the innermost function (or type, or JS
    test) holding it.

    Python by its syntax tree (`TestX.test_y`); Swift, JavaScript/TypeScript and shell by the braces of executable
    code, each named block joining the path (`FooTests.testBar`, `describe title.test title`). One lexer
    (`_lexical_positions`) masks strings, templates, regex literals and comments for both. An unnamed block (a
    closure, an `if`) adds nothing. Outside every named block: MODULE_SCOPE.
    """
    if path_suffix == ".py":
        return _python_line_functions(text)
    return _brace_line_functions(text, path_suffix)


def file_functions(text: str, path_suffix: str) -> set[str]:
    """Every function (or type, or JS test) name TEXT declares, qualified, with each enclosing name on its own."""
    found = {MODULE_SCOPE}
    for name in line_functions(text, path_suffix):
        if name.startswith(UNRESOLVED_SCOPE_PREFIX):
            continue
        parts = name.split(".")
        found.update(".".join(parts[: count + 1]) for count in range(len(parts)))
    return found


def _with_functions(findings: list[Finding], path_suffix: str, text: str) -> list[Finding]:
    if not findings:
        return findings
    names = line_functions(text, path_suffix)
    return [
        replace(finding, function=names[finding.line - 1] if 0 < finding.line <= len(names) else MODULE_SCOPE)
        for finding in findings
    ]


_RUST_FN = re.compile(r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:const\s+)?(?:async\s+)?(?:unsafe\s+)?fn\s+\w+")
_RUST_TEST_CFG = re.compile(r"^\s*#\[cfg\((?:all\(\s*)?test\b")
_RUST_SHORT_EXPIRY = re.compile(r"\bnow_ms\(\)\s*\+\s*(\d[\d_]*)(?![\w.])")
_RUST_SHORT_EXPIRY_MS = 10_000
_RUST_WALL_CLOCK_LOOP = re.compile(r"^\s*while\b.*\bnow_ms\(\)")
_RUST_SLEEP = re.compile(
    r"\b(?:thread|time)::sleep\s*\(\s*(?:std::time::|tokio::time::)?Duration::from_(millis|secs)\(\s*(\d[\d_]*)\s*\)"
)
_RUST_FAKE_CLOCK = re.compile(r"\btest_clock::|\bstart_paused\b|\bManualClock\b|\btime::pause\(")
_RUST_FLOCK_EXCLUSIVE = re.compile(r"\bflock\(\s*(\w+)\.as_raw_fd\(\)\s*,\s*libc::LOCK_EX\b")
_RUST_WRITES_FILE = re.compile(r"\bfs::(?:copy\([^,]+,\s*&?(\w+)\s*\)|write\(\s*&?(\w+)\s*,)")
_RUST_ASSERTION = re.compile(r"^\s*(?:debug_)?assert(?:_eq|_ne|_matches)?!\s*\(")


def _rust_code_lines(raw_lines: list[str]) -> list[str]:
    """Each line with its `//` comment and the inside of its string literals blanked, and block
    comments and raw strings across lines blanked whole (a lexer for brace counting, not Rust's)."""
    code: list[str] = []
    in_block = 0
    raw_end: Optional[str] = None
    for line in raw_lines:
        out: list[str] = []
        i = 0
        in_string = False
        while i < len(line):
            if raw_end is not None:
                if line.startswith(raw_end, i):
                    out.append(" " * len(raw_end))
                    i += len(raw_end)
                    raw_end = None
                else:
                    out.append(" ")
                    i += 1
                continue
            if in_block:
                if line.startswith("*/", i):
                    in_block -= 1
                    out.append("  ")
                    i += 2
                elif line.startswith("/*", i):
                    in_block += 1
                    out.append("  ")
                    i += 2
                else:
                    out.append(" ")
                    i += 1
                continue
            ch = line[i]
            if in_string:
                if ch == "\\":
                    out.append("  ")
                    i += 2
                    continue
                if ch == '"':
                    in_string = False
                    out.append(ch)
                else:
                    out.append(" ")
                i += 1
                continue
            if line.startswith("//", i):
                break
            if line.startswith("/*", i):
                in_block += 1
                out.append("  ")
                i += 2
                continue
            raw = re.match(r'b?r(#*)"', line[i:])
            if raw and (i == 0 or not (line[i - 1].isalnum() or line[i - 1] == "_")):
                raw_end = '"' + raw.group(1)
                out.append(" " * raw.end())
                i += raw.end()
                continue
            if ch == "'" and re.match(r"'(?:\\.|[^\\'])'", line[i:]):
                char_len = re.match(r"'(?:\\.|[^\\'])'", line[i:]).end()
                out.append(" " * char_len)
                i += char_len
                continue
            if ch == '"':
                in_string = True
            out.append(ch)
            i += 1
        code.append("".join(out))
    return code


def _rust_test_code_start(rel_posix: str, code: list[str]) -> Optional[int]:
    """The first line of `rel_posix`'s test code: 0 for a test file, else its first
    `#[cfg(test)]`; None when it has none."""
    path = "/" + rel_posix
    if path.endswith("_tests.rs") or path.endswith("/tests.rs") or "/tests/" in path:
        return 0
    return next((i for i, line in enumerate(code) if _RUST_TEST_CFG.match(line)), None)


def _rust_functions(code: list[str], start: int) -> Iterable[tuple[int, int]]:
    """`(first, last)` of each outermost fn from line `start` on, its body found by braces."""
    i = start
    while i < len(code):
        match = _RUST_FN.match(code[i])
        if not match:
            i += 1
            continue
        depth = 0
        opened = False
        j = i
        while j < len(code):
            depth += code[j].count("{") - code[j].count("}")
            opened = opened or "{" in code[j]
            if opened and depth <= 0:
                break
            if not opened and code[j].rstrip().endswith(";"):
                break
            j += 1
        yield i, min(j, len(code) - 1)
        i = j + 1


def _rust_sleep_ms(line: str) -> Optional[int]:
    match = _RUST_SLEEP.search(line)
    if not match:
        return None
    amount = int(match.group(2).replace("_", ""))
    return amount if match.group(1) == "millis" else amount * 1000


def detect_rust_wall_clock_expiry(code: list[str], start: int) -> list[int]:
    hits: list[int] = []
    for first, last in _rust_functions(code, start):
        body = code[first : last + 1]
        if any(_RUST_FAKE_CLOCK.search(line) for line in body):
            continue
        statement_indent = None
        for line in body[1:]:
            if line.strip():
                statement_indent = len(line) - len(line.lstrip())
                break
        for k, line in enumerate(body):
            match = _RUST_SHORT_EXPIRY.search(line)
            if not match:
                continue
            ahead = int(match.group(1).replace("_", ""))
            if ahead >= _RUST_SHORT_EXPIRY_MS:
                continue
            for later in body[k + 1 :]:
                if _RUST_WALL_CLOCK_LOOP.match(later):
                    hits.append(first + k)
                    break
                slept = _rust_sleep_ms(later)
                at_test_level = len(later) - len(later.lstrip()) == statement_indent
                if slept is not None and slept >= ahead and at_test_level:
                    hits.append(first + k)
                    break
    return hits


def detect_rust_flock_released_by_close(code: list[str], start: int) -> list[int]:
    hits: list[int] = []
    for first, last in _rust_functions(code, start):
        body = code[first : last + 1]
        for k, line in enumerate(body):
            match = _RUST_FLOCK_EXCLUSIVE.search(line)
            if not match:
                continue
            name = re.escape(match.group(1))
            unlocked = re.compile(r"\bflock\(\s*" + name + r"\.as_raw_fd\(\)\s*,\s*libc::LOCK_UN\b")
            closed = re.compile(r"^\s*drop\(\s*" + name + r"\s*\)\s*;")
            for n in range(k + 1, len(body)):
                if unlocked.search(body[n]):
                    break
                if closed.match(body[n]):
                    following = next((later for later in body[n + 1 :] if later.strip()), "")
                    if _RUST_ASSERTION.match(following):
                        hits.append(first + n)
                    break
    return hits


def detect_rust_exec_of_file_written_in_process(code: list[str], start: int) -> list[int]:
    hits: list[int] = []
    for first, last in _rust_functions(code, start):
        body = code[first : last + 1]
        for k, line in enumerate(body):
            match = _RUST_WRITES_FILE.search(line)
            if not match:
                continue
            name = re.escape(match.group(1) or match.group(2))
            runs = re.compile(r"\bCommand::new\(\s*&?" + name + r"\s*\)")
            if any(runs.search(later) for later in body[k + 1 :]):
                hits.append(first + k)
    return hits


def scan_rust_text(rel_posix: str, text: str) -> list[Finding]:
    # Most Rust files have no rule's anchor: skip the lexer for them (6,500 files).
    if "now_ms()" not in text and "LOCK_EX" not in text and "Command::new" not in text:
        return []
    raw_lines = text.splitlines()
    code = _rust_code_lines(raw_lines)
    start = _rust_test_code_start(rel_posix, code)
    if start is None:
        return []
    findings = [
        Finding(rel_posix, i + 1, RULE_WALL_CLOCK_EXPIRY, raw_lines[i].strip())
        for i in detect_rust_wall_clock_expiry(code, start)
    ]
    findings += [
        Finding(rel_posix, i + 1, RULE_FLOCK_RELEASED_BY_CLOSE, raw_lines[i].strip())
        for i in detect_rust_flock_released_by_close(code, start)
    ]
    findings += [
        Finding(rel_posix, i + 1, RULE_EXEC_OF_FILE_WRITTEN_IN_PROCESS, raw_lines[i].strip())
        for i in detect_rust_exec_of_file_written_in_process(code, start)
    ]
    findings.sort(key=lambda f: (f.line, f.rule))
    return findings


def scan_text(rel_posix: str, text: str) -> list[Finding]:
    suffix = pathlib.PurePosixPath(rel_posix).suffix
    if suffix == ".rs":
        return scan_rust_text(rel_posix, text)
    raw_lines = text.splitlines()
    code_lines = _code_lines(text, suffix)
    findings: list[Finding] = []
    if _NETWORK_VERB.search(text) and _contains_public_network_url(text):
        network_source = _strip_comments(text, suffix)
        live_network_lines = {
            start_line + chunk.count("\n", 0, offset)
            for start_line, chunk in _logical_network_chunks(network_source, suffix)
            for offset in _live_network_verb_offsets(chunk, suffix)
        }
        live_network_lines.update(
            1 + network_source.count("\n", 0, offset)
            for offset in _stored_fluent_client_verb_offsets(
                network_source,
                suffix,
            )
        )
        live_network_lines.update(
            1 + network_source.count("\n", 0, offset)
            for offset in _xhr_open_network_verb_offsets(network_source, suffix)
        )
    else:
        live_network_lines = set()

    for i, code in enumerate(code_lines):
        if not code.strip():
            continue
        line_no = i + 1
        snippet = raw_lines[i].strip()

        if detect_assert_on_duration(code, suffix):
            findings.append(Finding(rel_posix, line_no, RULE_ASSERT_ON_DURATION, snippet))
        if line_no in live_network_lines:
            findings.append(Finding(rel_posix, line_no, RULE_LIVE_NETWORK_HOST, snippet))
        if detect_fixed_port_bind(code, suffix):
            findings.append(Finding(rel_posix, line_no, RULE_FIXED_PORT_BIND, snippet))
        if detect_sleep_then_assert(code_lines, i, suffix):
            findings.append(Finding(rel_posix, line_no, RULE_SLEEP_THEN_ASSERT, snippet))
        if detect_yield_count_poll(code_lines, i, suffix):
            findings.append(Finding(rel_posix, line_no, RULE_YIELD_COUNT_POLL, snippet))
        if detect_wall_clock_window(code, suffix):
            findings.append(Finding(rel_posix, line_no, RULE_WALL_CLOCK_WINDOW, snippet))

    duration_lines = {f.line for f in findings if f.rule == RULE_ASSERT_ON_DURATION}
    for duration_line in detect_assert_on_duration_through_name(code_lines, suffix, text):
        if duration_line + 1 not in duration_lines:
            findings.append(
                Finding(rel_posix, duration_line + 1, RULE_ASSERT_ON_DURATION, raw_lines[duration_line].strip())
            )

    git_line = detect_git_temp_repo_maintenance(code_lines, text, suffix, rel_posix)
    if git_line is not None:
        findings.append(
            Finding(rel_posix, git_line + 1, RULE_GIT_TEMP_REPO_MAINTENANCE, raw_lines[git_line].strip())
        )
    for env_line in detect_git_fixture_env_dropped(code_lines, suffix, text):
        findings.append(Finding(rel_posix, env_line + 1, RULE_GIT_FIXTURE_ENV_DROPPED, raw_lines[env_line].strip()))
    for bare_line in detect_git_bare_repo_unmanaged(code_lines, suffix, text):
        findings.append(Finding(rel_posix, bare_line + 1, RULE_GIT_BARE_REPO_UNMANAGED, raw_lines[bare_line].strip()))
    for tmp_line in detect_predictable_tmp_path(raw_lines, rel_posix):
        findings.append(Finding(rel_posix, tmp_line + 1, RULE_PREDICTABLE_TMP_PATH, raw_lines[tmp_line].strip()))
    write_line = detect_git_write_without_fixture(code_lines, text, rel_posix)
    if write_line is not None:
        findings.append(
            Finding(rel_posix, write_line + 1, RULE_GIT_WRITE_WITHOUT_FIXTURE, raw_lines[write_line].strip())
        )
    for trap_line in detect_git_fixture_exit_trap(code_lines, suffix, text):
        findings.append(Finding(rel_posix, trap_line + 1, RULE_GIT_FIXTURE_EXIT_TRAP, raw_lines[trap_line].strip()))
    for trap_line in detect_exit_trap_reraise_order(code_lines, rel_posix, text):
        findings.append(Finding(rel_posix, trap_line + 1, RULE_EXIT_TRAP_RERAISE_ORDER, raw_lines[trap_line].strip()))
    findings.sort(key=lambda f: (f.line, f.rule))
    return _with_functions(findings, suffix, text)


def scan_git_fixture_exit_traps(rel_posix: str, text: str) -> list[Finding]:
    """Exactly the exit-trap findings from scan_text, without evaluating unrelated rules."""
    suffix = pathlib.PurePosixPath(rel_posix).suffix
    if suffix != ".sh":
        return []
    raw_lines = text.splitlines()
    return [
        Finding(rel_posix, line + 1, RULE_GIT_FIXTURE_EXIT_TRAP, raw_lines[line].strip())
        for line in detect_git_fixture_exit_trap([], suffix, text)
    ]


def collect_findings(repo_root: pathlib.Path, roots: Iterable[str], *,
                     exit_traps_only: bool = False) -> list[Finding]:
    findings: list[Finding] = []
    for root in roots:
        root_path = repo_root / root
        if not root_path.exists():
            continue
        if root_path.is_file():
            candidates = [root_path]
        else:
            pattern = "*.sh" if exit_traps_only else "*"
            candidates = sorted(p for p in root_path.rglob(pattern) if p.is_file())
        for path in candidates:
            if exit_traps_only and path.suffix != ".sh":
                continue
            try:
                rel_posix = path.relative_to(repo_root).as_posix()
            except ValueError:
                rel_posix = path.as_posix()
            if is_ignored_path(rel_posix):
                continue
            if not _looks_like_test_file(rel_posix, root):
                continue
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            scanner = scan_git_fixture_exit_traps if exit_traps_only else scan_text
            findings.extend(scanner(rel_posix, text))
    findings.sort(key=lambda f: (f.path, f.line, f.rule))
    return findings


# ---------------------------------------------------------------------------
# Allowlist
# ---------------------------------------------------------------------------


ALLOWLIST_HEADER = (
    "# Test-determinism gate allowlist, one entry per function.\n"
    "# Format: relpath<TAB>function<TAB>rule<TAB>reason\n"
    "# An entry suppresses the findings of RULE inside FUNCTION of RELPATH only: a new finding in another\n"
    "# function of the same file still fails. `function` is what --json and each finding line print after\n"
    "# 'in' (Python `Class.method`, Swift `Type.method`, a JS test's title path, or <module>).\n"
    "# --strict fails on an entry that no longer matches any finding (\"stale entry\"): delete it; and on one\n"
    "# whose function its file does not declare (\"missing function\"): rename or delete it.\n"
    "# A reason that starts with 'hang guard:' marks a deadline-only bound, well above any normal run, that\n"
    "# exists so a hang fails instead of stalling CI; it says what would hang. Every other entry is old debt:\n"
    "# tests/test_determinism_allowlist_ratchet.py lets that debt only shrink. Fix a new finding (a recorded\n"
    "# clock, a real completion signal, or the n-vs-4n scaling ratio) instead of listing it.\n"
)
HANG_GUARD_PREFIX = "hang guard:"


@dataclass(frozen=True)
class AllowlistEntry:
    path: str
    function: str
    rule: str
    reason: str
    line: int  # 1-based line in the allowlist file

    def key(self) -> tuple[str, str, str]:
        return (self.path, self.function, self.rule)

    @property
    def is_hang_guard(self) -> bool:
        return self.reason.lower().startswith(HANG_GUARD_PREFIX)


def load_allowlist_entries(path: pathlib.Path) -> list[AllowlistEntry]:
    entries: list[AllowlistEntry] = []
    if not path.exists():
        return entries
    seen: dict[tuple[str, str, str], int] = {}
    with path.open("r", encoding="utf-8") as handle:
        for line_number, raw in enumerate(handle, start=1):
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            parts = [part.strip() for part in line.split("\t")]
            if len(parts) != 4 or not all(parts):
                hint = ""
                if len(parts) in (2, 3) and parts[1] in ALL_RULES:
                    hint = " (a per-file entry: name the function its findings sit in)"
                raise ValueError(f"{path}:{line_number}: expected 'relpath<TAB>function<TAB>rule<TAB>reason'{hint}")
            rel_path, function, rule, reason = parts
            if rule not in ALL_RULES:
                raise ValueError(f"{path}:{line_number}: unknown rule {rule!r}")
            if function.startswith(UNRESOLVED_SCOPE_PREFIX):
                raise ValueError(
                    f"{path}:{line_number}: {function} is no function: a finding after a slash the lexer cannot "
                    "read is never allowlisted; make that token unambiguous and delete the entry"
                )
            entry = AllowlistEntry(rel_path, function, rule, reason, line_number)
            if entry.key() in seen:
                raise ValueError(f"{path}:{line_number}: duplicate of line {seen[entry.key()]}")
            seen[entry.key()] = line_number
            entries.append(entry)
    return entries


def load_allowlist(path: pathlib.Path) -> set[tuple[str, str, str]]:
    return {entry.key() for entry in load_allowlist_entries(path)}


def write_allowlist(
    path: pathlib.Path, findings: list[Finding], reasons: Optional[dict[tuple[str, str, str], str]] = None
) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    keys = sorted({f.key() for f in findings if not f.function.startswith(UNRESOLVED_SCOPE_PREFIX)})
    with path.open("w", encoding="utf-8") as handle:
        handle.write(ALLOWLIST_HEADER)
        for key in keys:
            rel_path, function, rule = key
            reason = (reasons or {}).get(key, "grandfathered")
            handle.write(f"{rel_path}\t{function}\t{rule}\t{reason}\n")


def filter_allowlisted(
    findings: list[Finding], allow: set[tuple[str, str, str]]
) -> tuple[list[Finding], list[Finding]]:
    active: list[Finding] = []
    suppressed: list[Finding] = []
    for finding in findings:
        if finding.key() in allow:
            suppressed.append(finding)
        else:
            active.append(finding)
    return active, suppressed


def _tracked_but_absent(repo_root: pathlib.Path, paths: list[str]) -> set[str]:
    """Of PATHS (missing on disk), those git still tracks: a sparse checkout left them out, they are not gone."""
    if not paths:
        return set()
    import subprocess

    try:
        listed = subprocess.run(
            ["git", "-C", str(repo_root), "ls-files", "-z", "--", *paths],
            capture_output=True, check=True, timeout=60,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return set(paths)  # no git to ask: judge none of them stale
    return {item.decode("utf-8", "replace") for item in listed.split(b"\0") if item}


def missing_function_entries(entries: list[AllowlistEntry], repo_root: pathlib.Path) -> list[AllowlistEntry]:
    """Entries whose function their file does not declare (renamed, moved or misspelt): such an entry can never
    match a finding. A file missing from the checkout is left to `stale_entries`."""
    declared: dict[str, set[str]] = {}
    missing: list[AllowlistEntry] = []
    for entry in entries:
        if entry.function == MODULE_SCOPE:
            continue
        if entry.path not in declared:
            path = repo_root / entry.path
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            declared[entry.path] = file_functions(text, pathlib.PurePosixPath(entry.path).suffix)
        if entry.function not in declared[entry.path]:
            missing.append(entry)
    return missing


def stale_entries(
    entries: list[AllowlistEntry], findings: list[Finding], repo_root: Optional[pathlib.Path] = None
) -> list[AllowlistEntry]:
    """Entries no finding matches. A file a sparse checkout left out is not judged (its findings were not seen)."""
    found = {finding.key() for finding in findings}
    stale = [entry for entry in entries if entry.key() not in found]
    if repo_root is None:
        return stale
    absent = [entry.path for entry in stale if not (repo_root / entry.path).exists()]
    unseen = _tracked_but_absent(repo_root, sorted(set(absent)))
    return [entry for entry in stale if entry.path not in unseen]


# ---------------------------------------------------------------------------
# Self-test
# ---------------------------------------------------------------------------


def _isolated_import_self_test() -> list[str]:
    """isolated-import on real files: 3 that fail under `python3 -I` and 3 that load."""
    import tempfile

    sibling = "import sys\nimport git_fixture_env\n"
    by_path = (
        "import importlib.util\nfrom os import path\n"
        "spec = importlib.util.spec_from_file_location('git_fixture_env', "
        "path.join(path.dirname(path.abspath(__file__)), 'git_fixture_env.py'))\n"
        "m = importlib.util.module_from_spec(spec)\nspec.loader.exec_module(m)\n"
    )
    cases = [
        # (path, source, flagged)
        ("tests/test_sibling_import.py", sibling, True),
        ("tests/test_from_import.py", "from git_fixture_env import fixture_env\n", True),
        ("scripts/cmux-next/tests/test_tests_dir_import.py", "import helper_in_tests\n", True),
        ("tests/test_by_path.py", by_path, False),
        ("tests/test_stdlib_only.py", "import json\nimport unittest\n", False),
        # A missing third-party package is not a -I failure.
        ("tests/test_third_party.py", "import not_a_real_package_x9\n", False),
    ]
    failures: list[str] = []
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        (root / "tests").mkdir()
        (root / "scripts/cmux-next/tests").mkdir(parents=True)
        (root / "tests/git_fixture_env.py").write_text("VALUE = 1\n")
        (root / "tests/helper_in_tests.py").write_text("VALUE = 1\n")
        for rel, source, flagged in cases:
            (root / rel).write_text(source)
            finding = isolated_import_finding(root, rel)
            if flagged and finding is None:
                failures.append(f"ISOLATED {rel}: expected {RULE_ISOLATED_IMPORT}")
            if not flagged and finding is not None:
                failures.append(f"ISOLATED {rel}: unexpected {finding.format()}")
    return failures


# One source per construct the lexer masks. Each holds a finding after the construct, in a function the
# construct must not end or open: a brace (or, for Python, a line) inside it once moved the finding into the
# wrong function, or hid it. (label, path, source, rule, {line: function}).
_JS_SLEEP = "    await new Promise((r) => setTimeout(r, 200));\n    expect(drawn).toBe(true);\n"
_SWIFT_SLEEP = "        try await Task.sleep(for: .milliseconds(5))\n        XCTAssertTrue(done)\n"


def _js_attribution_fixture(construct: str) -> str:
    """A describe with test `a` holding CONSTRUCT, then test `b` sleeping: the sleep belongs to `pane.b`."""
    return (
        "describe('pane', () => {\n"
        "  it('a', () => {\n"
        f"{construct}"
        "  });\n"
        "  it('b', async () => {\n"
        f"{_JS_SLEEP}"
        "  });\n"
        "});\n"
    )


def _swift_attribution_fixture(construct: str) -> str:
    """A type with func `a` holding CONSTRUCT, then func `b` sleeping: the sleep belongs to `PaneTests.b`."""
    return (
        "final class PaneTests: XCTestCase {\n"
        "    func a() {\n"
        f"{construct}"
        "    }\n"
        "    func b() async throws {\n"
        f"{_SWIFT_SLEEP}"
        "    }\n"
        "}\n"
    )


def _sleep_line(source: str) -> int:
    return next(i + 1 for i, line in enumerate(source.splitlines()) if "sleep" in line or "setTimeout" in line)


_ATTRIBUTION_CONSTRUCTS: list[tuple[str, str, str]] = [
    # (label, path, the construct inside the first function)
    ("js regex literal with {", "web/tests/a1.test.ts", "    const re = /foo\\{bar/;\n"),
    ("js regex literal with }, after a division", "web/tests/a2.test.ts",
     "    const half = { w: total / 2 }; const re = /\\}+/g;\n"),
    ("js regex literal with a class and a slash", "web/tests/a3.test.ts", "    const re = /[/{]x/;\n"),
    ("js multi-line template literal", "web/tests/a4.test.ts", "    const css = `\n      .a {\n    `;\n"),
    ("js template literal with nested ${} and a template in it", "web/tests/a5.test.tsx",
     "    const s = `x ${y ? `{` : \"}\"} z`;\n"),
    ("js block comment over lines", "web/tests/a6.test.mjs", "    /* a brace\n       } in a comment */\n"),
    ("js one-line block comment", "web/tests/a7.test.js", "    f(/* { */ 1);\n"),
    ("js line comment after a string with an apostrophe", "web/tests/a8.test.ts",
     "    const a = \"it's\"; // {\n"),
    # A `)` that ends an if, while, for or with head starts a statement: the slash after it opens a regex literal.
    ("js regex literal after an if head", "web/tests/b1.test.ts", "    if (ok) /foo{bar/.test(value);\n"),
    ("js regex literal after a while head", "web/tests/b2.test.ts", "    while (ok) /a{/.exec(s);\n"),
    ("js regex literal after a for head", "web/tests/b3.test.ts", "    for (const x of xs) /a{/.test(x);\n"),
    ("js regex literal after a for await head", "web/tests/b4.test.ts",
     "    for await (const x of xs) /a{/.test(x);\n"),
    ("js regex literal after a with head", "web/tests/b5.test.js", "    with (o) /a{/.test(s);\n"),
    # The `)` of a call is an expression's end: the slash after it divides (inside the head), and the head's own
    # `)` still starts a regex literal.
    ("js division after a call's ) in an if head", "web/tests/b6.test.ts", "    if (f(x) / 2) /a{/.test(s);\n"),
    # A keyword is a keyword only as a whole name (not the end of `πif`, not the private `#if`): a slash after
    # the call `πif(x)` divides (review of #41341, F1).
    ("js division after a call to a name ending in if", "web/tests/b8.test.ts", "    const r = { w: πif(x) / 2 };\n"),
    ("js division after a call to a private #if", "web/tests/b9.test.ts",
     "    const r = { w: this.#if(x) / 2 };\n"),
    ("js division after a name ending in return", "web/tests/b10.test.ts",
     "    const r = { w: πreturn / 2 }; const re = /\\}/;\n"),
    # `/>` is a self-closing tag's only inside a JSX open tag; after a block's `}` it opens a regex literal (F3).
    ("js regex literal starting /> after a block's }", "web/tests/b11.test.ts", "    if (ok) {} />foo{/.test(s);\n"),
    # A `}` is a block's or an object's by the token before its `{`: after a block a slash starts a regex literal,
    # after an object it divides.
    ("js regex literal after an if block's }", "web/tests/b12.test.ts", "    if (ok) {} /a{/.test(s);\n"),
    ("js regex literal after a switch block's }", "web/tests/b13.test.ts", "    switch (k) {} /a{/.test(s);\n"),
    ("js regex literal after a finally block's }", "web/tests/b14.test.ts",
     "    try {} finally {} /a{/.test(s);\n"),
    ("js division after an assigned object's }", "web/tests/b15.test.ts",
     "    const a = {} / 2; const re = /\\}/;\n"),
    ("js division after a returned object's }", "web/tests/b16.test.ts",
     "    const f = () => { return {} / 2; };\n"),
    ("js division after an object's } in a template field", "web/tests/b17.test.ts",
     "    const t = `${ {} / 2 }`; const re = /\\}/;\n"),
    # A JSX element's children are text: a `//` in them is no comment, and the code after the element is code.
    ("jsx text holding //", "web/tests/b18.test.tsx", "    const el = <a>http://x</a>; const o = {\n      a: 1 };\n"),
    ("jsx text holding // and a hole", "web/tests/b19.test.tsx",
     "    const el = <p>see http://x {name}</p>; const o = {\n      a: 1 };\n"),
    # A line terminator after `return` or `yield` ends the statement (ASI), also inside a comment: the `{}` on the next
    # line is a block, and the slash after it starts a regex literal (review of #41357, F1).
    ("js regex literal after a block on the line after return", "web/tests/b20.test.ts",
     "    return\n    {} /a{/.test(s);\n"),
    ("js regex literal after return, a comment over lines and a block", "web/tests/b21.test.ts",
     "    return /*\n    */ {} /a{/.test(s);\n"),
    ("js regex literal after return, a line comment and a block", "web/tests/b22.test.ts",
     "    return // why\n    {} /a{/.test(s);\n"),
    ("js regex literal after a block on the line after yield", "web/tests/b23.test.ts", "    yield\n    {} /a{/.test(s);\n"),
    # ECMAScript identifiers continue with U+200C and U+200D: `x\u200cif` is one name, not `x` and `if` (F2).
    ("js division after a call to a name joined by ZWNJ", "web/tests/b24.test.ts",
     "    const r = { w: x\u200cif(y) / 2 };\n"),
    ("js division after a name joined by ZWJ", "web/tests/b25.test.ts",
     "    const r = { w: x\u200dreturn / 2 }; const re = /\\}/;\n"),
    ("jsx text holding // in a .js file", "web/tests/b26.test.js",
     "    const el = <a>http://x</a>; const o = {\n      a: 1 };\n"),
    # A bare attribute named extends keeps a JSX tag: only a generic arrow's `<T extends U>(x) =>` is type
    # parameters (review of #41377, F1).
    ("jsx bare attribute named extends before a spread", "web/tests/b29.test.tsx",
     "    const el = <Tile extends {...props} />; const re = /\\}/;\n"),
    ("jsx bare attribute named extends before children", "web/tests/b30.test.tsx",
     "    const el = <Tile extends>//x</Tile>; const o = {\n      a: 1 };\n"),
    # Blanks are ECMAScript's: U+00A0 after a type parameter's name still makes `<T = string>` type parameters (F2).
    ("tsx defaulted type parameter after U+00A0", "web/tests/b31.test.tsx",
     "    const f = <T\u00a0= string>(x: T) => x / 2; const re = /\\}/;\n"),
    # A `!` right after a name is TypeScript's postfix non-null assertion: the `<` after it compares (F3).
    ("tsx comparison after a non-null assertion", "web/tests/b32.test.tsx",
     "    const n = value! <limit > floor; const o = {\n      a: 1 };\n"),
    # The type-parameter lookahead reads `<` and `>` as brackets only in the type parameter list, and JSX in a
    # parameter default as JSX: a comparison in a template hole, or a closing tag's slash, leaves the arrow an arrow
    # (review of #41452, F1 and F2).
    ("tsx generic arrow with a comparison in a default's template hole", "web/tests/b33.test.tsx",
     "    const f = <T extends U>(x = `${a < b}`) => x; const o = {\n      a: 1 };\n"),
    ("tsx generic arrow with JSX in a parameter default", "web/tests/b34.test.tsx",
     "    const f = <T extends U>(x = <div></div>) => x; const o = {\n      a: 1 };\n"),
    ("swift multi-line string", "cmuxTests/A1Tests.swift", "        let json = \"\"\"\n        {\"a\": 1\n        \"\"\"\n"),
    ("swift raw string with quotes", "cmuxTests/A2Tests.swift", "        let s = #\"a \"{\" b\"#\n"),
    ("swift multi-line raw string", "cmuxTests/A3Tests.swift",
     "        let t = #\"\"\"\n        } \"\\(not interpolated)\n        \"\"\"#\n"),
    ("swift nested block comment", "cmuxTests/A4Tests.swift", "        /* outer /* { */ still a comment */\n"),
    ("swift interpolation holding a string", "cmuxTests/A5Tests.swift",
     "        let u = \"\\(flag ? \"}\" : \"\")\"\n"),
]

ATTRIBUTION_FIXTURES: list[tuple[str, str, str, str, dict[int, str]]] = []
for _label, _path, _construct in _ATTRIBUTION_CONSTRUCTS:
    if _path.endswith(".swift"):
        _source, _want = _swift_attribution_fixture(_construct), "PaneTests.b"
    else:
        _source, _want = _js_attribution_fixture(_construct), "pane.b"
    ATTRIBUTION_FIXTURES.append((_label, _path, _source, RULE_SLEEP_THEN_ASSERT, {_sleep_line(_source): _want}))
ATTRIBUTION_FIXTURES += [
    # Python that does not parse goes by indentation: the lines of a triple-quoted string are text.
    (
        "python triple-quoted string at column 0 (indentation fallback)",
        "tests/test_a1.py",
        "print 'legacy'\n"
        "class Waits(unittest.TestCase):\n"
        "    def test_a(self):\n"
        "        doc = \"\"\"\n"
        "def fake():\n"
        "class Fake:\n"
        "\"\"\"\n"
        "        time.sleep(0.5)\n"
        "        self.assertTrue(done())\n",
        RULE_SLEEP_THEN_ASSERT,
        {8: "Waits.test_a"},
    ),
    # A timing name lives until its block ends: a brace in a regex literal ends nothing.
    (
        "js regex literal with } inside a timed test",
        "web/tests/a9.test.ts",
        "it('times', () => {\n"
        "  const started = performance.now();\n"
        "  const took = performance.now() - started;\n"
        "  const re = /\\}/;\n"
        "  expect(took).toBeLessThan(100);\n"
        "});\n",
        RULE_ASSERT_ON_DURATION,
        {5: "times"},
    ),
    (
        "swift multi-line string with } inside a timed test",
        "cmuxTests/A6Tests.swift",
        "final class TimeTests: XCTestCase {\n"
        "    func testTook() {\n"
        "        let start = ContinuousClock.now\n"
        "        let took = ContinuousClock.now - start\n"
        "        let text = \"\"\"\n"
        "        }\n"
        "        \"\"\"\n"
        "        XCTAssertLessThan(took, .seconds(1))\n"
        "    }\n"
        "}\n",
        RULE_ASSERT_ON_DURATION,
        {8: "TimeTests.testTook"},
    ),
    # Python's timing scope is its function by indentation: a triple-quoted string's column-0 line ends nothing.
    (
        "python triple-quoted string at column 0 inside a timed test",
        "tests/test_a2.py",
        "import time\n"
        "def test_t():\n"
        "    started = time.perf_counter()\n"
        "    took = time.perf_counter() - started\n"
        "    doc = \"\"\"\n"
        "x\n"
        "\"\"\"\n"
        "    assert took < 0.5\n",
        RULE_ASSERT_ON_DURATION,
        {8: "test_t"},
    ),
]

# A slash after a `}` whose `{` follows a `:` may start a regex literal (a label's or a case's block) or divide (an
# object's value): the lexer does not guess, and every line from there on names no function.
ATTRIBUTION_FIXTURES.append(
    (
        "js slash after a label's } is unresolved",
        "web/tests/b7.test.ts",
        _js_attribution_fixture("    label: { run(); }\n    /a{/.test(s);\n"),
        RULE_SLEEP_THEN_ASSERT,
        {7: f"{UNRESOLVED_SCOPE_PREFIX}: regex literal or division at 4:5>"},
    )
)

# `a <b` is a comparison, not a JSX tag: the `{}` after it (a block, by ASI) is no attribute, and the slash after
# that is not a tag's `/>`. The lexer cannot tell the block from an object there, so it does not guess (F3).
for _suffix in (".ts", ".tsx", ".js"):
    ATTRIBUTION_FIXTURES.append(
        (
            f"js comparison then a block's }} and a slash ({_suffix})",
            f"web/tests/b27.test{_suffix}",
            _js_attribution_fixture("    a <b\n    {} />foo{/.test(s);\n"),
            RULE_SLEEP_THEN_ASSERT,
            {7: f"{UNRESOLVED_SCOPE_PREFIX}: regex literal or division at 4:8>"},
        )
    )

# After a `}` the lexer cannot classify (a label's block or an object's value), `<a>` may open a JSX element or
# compare: unresolved, never a guess.
ATTRIBUTION_FIXTURES.append(
    (
        "jsx tag or comparison after a label's } is unresolved",
        "web/tests/b28.test.tsx",
        _js_attribution_fixture("    label: {} <a>http://x</a>; const o = {\n      a: 1 };\n"),
        RULE_SLEEP_THEN_ASSERT,
        {7: f"{UNRESOLVED_SCOPE_PREFIX}: JSX tag or comparison at 3:15>"},
    )
)

# Guards: what the lexer must still read as code (each passed before the lexer too).
ATTRIBUTION_GUARDS: list[tuple[str, str, str, str, dict[int, str]]] = [
    ("js division is no regex literal", "web/tests/g1.test.ts",
     _js_attribution_fixture("    const r = { a: x / 2, b: y / 3 };\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("js division after a call's )", "web/tests/g4.test.ts",
     _js_attribution_fixture("    const r = { w: f(x) / 2, h: g(y) / 3 };\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("jsx self-closing tag after an attribute's }", "web/tests/g5.test.tsx",
     _js_attribution_fixture("    const el = <Tile size={2} />;\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("jsx self-closing tag after a spread's }", "web/tests/g6.test.tsx",
     _js_attribution_fixture("    const el = <Tile a=\"x\" b={c} {...props} />;\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("js division after an optional member call named if", "web/tests/g7.test.ts",
     _js_attribution_fixture("    const r = { w: x?.if(y) / 2 };\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    # Only a .tsx or .jsx file holds JSX; a generic arrow's type parameters are no tag in either.
    ("ts generic arrow is no JSX", "web/tests/g8.test.ts",
     _js_attribution_fixture("    const f = <T,>(x: T) => x / 2; const re = /\\}/;\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("ts comparisons are no JSX", "web/tests/g9.test.ts",
     _js_attribution_fixture("    const c = a < b > c; const re = /\\}/;\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("tsx generic arrow is no JSX", "web/tests/g10.test.tsx",
     _js_attribution_fixture("    const f = <T,>(x: T) => x / 2; const re = /\\}/;\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("tsx generic arrow with extends is no JSX", "web/tests/g11.test.tsx",
     _js_attribution_fixture("    const g = <T extends U>(x: T) => x / 2; const re = /\\}/;\n"), RULE_SLEEP_THEN_ASSERT,
     {6: "pane.b"}),
    ("jsx nested elements in a hole", "web/tests/g12.test.tsx",
     _js_attribution_fixture("    const el = <ul>{items.map((i) => <li key={i}>{i}</li>)}</ul>;\n"), RULE_SLEEP_THEN_ASSERT,
     {6: "pane.b"}),
    ("js division after a returned object on the same line", "web/tests/g13.test.ts",
     _js_attribution_fixture("    return {} / 2; const re = /\\}/;\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("jsx self-closing tag after an attribute's } in a .js file", "web/tests/g14.test.js",
     _js_attribution_fixture("    const el = <Tile size={2} />;\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("jsx attributes named extends", "web/tests/g15.test.tsx",
     _js_attribution_fixture("    const el = <div extends=\"x\" data-extends=\"y\">a // b</div>; const o = {\n      a: 1 };\n"),
     RULE_SLEEP_THEN_ASSERT, {7: "pane.b"}),
    ("tsx defaulted type parameters are no JSX", "web/tests/g16.test.tsx",
     _js_attribution_fixture("    const f = <T = string>(x: T) => x / 2; const re = /\\}/;\n"), RULE_SLEEP_THEN_ASSERT,
     {6: "pane.b"}),
    ("tsx constrained type parameter after U+00A0", "web/tests/g17.test.tsx",
     _js_attribution_fixture("    const f = <T extends\u00a0U = V>(x: T) => x / 2; const re = /\\}/;\n"),
     RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("tsx type parameter constrained by a function type", "web/tests/g18.test.tsx",
     _js_attribution_fixture("    const g = <T extends (x: number) => void>(f: T) => f / 2; const re = /\\}/;\n"),
     RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("tsx type parameter constrained by an object type, with a return type", "web/tests/g19.test.tsx",
     _js_attribution_fixture("    const g = <T extends { a: string }>(x: T): T => x / 2; const re = /\\}/;\n"),
     RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("jsx after a prefix not", "web/tests/g20.test.tsx",
     _js_attribution_fixture("    const ok = !<b>x</b>; const re = /\\}/;\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("js regex literal after return!", "web/tests/g21.test.ts",
     _js_attribution_fixture("    return!/a{/.test(s);\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("jsx text: an apostrophe and a closing tag", "web/tests/g2.test.tsx",
     _js_attribution_fixture("    const el = cond && <p>Don't {name}</p>;\n"), RULE_SLEEP_THEN_ASSERT, {6: "pane.b"}),
    ("python comment holding a triple quote", "tests/test_g3.py",
     "print 'legacy'\n"
     "class Waits(unittest.TestCase):\n"
     "    def test_a(self):\n"
     "        # \"\"\" not a string\n"
     "        marker = '\"\"\"'\n"
     "        time.sleep(0.5)\n"
     "        self.assertTrue(done())\n",
     RULE_SLEEP_THEN_ASSERT, {6: "Waits.test_a"}),
    # `<Tile extends U>({a < b}): x</Tile>` is a tag: a .jsx file has no type parameters, and in a .tsx file `({a < b})`
    # is no parameter list TypeScript parses, so it is unresolved there, never a guessed arrow. The sleep after the
    # tag is in its comment (review of #41464, F2).
    ("jsx tag named like a generic arrow, a comparison in a hole", "web/tests/g14.test.jsx",
     _js_attribution_fixture(
         "    const el = <Tile extends U>({a < b}): x</Tile>; // await new Promise((r) => setTimeout(r, 200));\n"
         "    expect(drawn).toBe(true);\n"
     ), RULE_SLEEP_THEN_ASSERT, {7: "pane.b"}),
    ("tsx tag named like a generic arrow, a comparison in a hole", "web/tests/g15.test.tsx",
     _js_attribution_fixture(
         "    const el = <Tile extends U>({a < b}): x</Tile>; // await new Promise((r) => setTimeout(r, 200));\n"
         "    expect(drawn).toBe(true);\n"
     ), RULE_SLEEP_THEN_ASSERT,
     {3: "<unresolved: JSX tag or comparison at 3:16>", 7: "<unresolved: JSX tag or comparison at 3:16>"}),
]


def _attribution_self_test() -> list[str]:
    import contextlib
    import io
    import tempfile

    failures: list[str] = []
    for label, rel, source, rule, want in ATTRIBUTION_FIXTURES + ATTRIBUTION_GUARDS:
        got = {f.line: f.function for f in scan_text(rel, source) if f.rule == rule}
        if got != want:
            failures.append(f"ATTRIBUTION {label} ({rel}): expected {want}, got {got}")
    # An unresolved finding fails --strict with its own message, and no allowlist entry hides it.
    unresolved_source = _js_attribution_fixture("    label: { run(); }\n    /a{/.test(s);\n")
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        (root / "web/tests").mkdir(parents=True)
        (root / "web/tests/b7.test.ts").write_text(unresolved_source)
        (root / "allow.txt").write_text(
            f"web/tests/b7.test.ts\tpane.b\t{RULE_SLEEP_THEN_ASSERT}\told debt\n"
        )
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = main(["--repo-root", tmp, "--allowlist", "allow.txt", "--strict"])
        output = out.getvalue()
    if (
        code != 1
        or "web/tests/b7.test.ts:7: sleep-then-assert unresolved: the lexer cannot tell whether the slash at 4:5"
        not in output
        or "1 unresolved" not in output
    ):
        failures.append(f"ATTRIBUTION unresolved --strict: expected an 'unresolved' failure, got {code}: {output!r}")

    # A scoped run (--roots, which judges no entry stale or missing) still fails an unresolved finding:
    # --write-allowlist leaves it out, and an entry naming it is refused.
    def scoped(allowlist: Optional[str], *flags: str) -> tuple[int, str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "web/tests").mkdir(parents=True)
            (root / "web/tests/b7.test.ts").write_text(unresolved_source)
            if allowlist is not None:
                (root / "allow.txt").write_text(allowlist)
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                code = main(["--repo-root", tmp, "--allowlist", "allow.txt", "--roots", "web/tests", *flags])
            written = (root / "allow.txt").read_text() if (root / "allow.txt").exists() else ""
        return code, out.getvalue(), written

    unresolved_function = f"{UNRESOLVED_SCOPE_PREFIX}: regex literal or division at 4:5>"
    code, output, written = scoped(None, "--write-allowlist")
    if code != 0 or UNRESOLVED_SCOPE_PREFIX in written or "1 unresolved finding(s) not written" not in output:
        failures.append(
            f"ATTRIBUTION unresolved --write-allowlist: expected no entry for it, got {code}: {output!r} {written!r}"
        )
    code, output, _ = scoped(written, "--strict")
    if code != 1 or "1 unresolved" not in output:
        failures.append(
            f"ATTRIBUTION unresolved --strict --roots after --write-allowlist: expected exit 1, got {code}: {output!r}"
        )
    code, output, _ = scoped(
        f"web/tests/b7.test.ts\t{unresolved_function}\t{RULE_SLEEP_THEN_ASSERT}\told debt\n", "--strict"
    )
    if code != 2 or "is no function" not in output:
        failures.append(
            f"ATTRIBUTION unresolved allowlist entry --strict --roots: expected it refused (exit 2), got {code}: "
            f"{output!r}"
        )
    return failures


# The regex-after-token table shared with manaflow-ai/cmux-platform's JS tokenizer: each row is a source and whether
# the text `echo` after its slash is code (a hit) or a comment. regex-after-token.json is a pinned byte copy (its .pin
# sidecar names the commit and sha256). Its "ranges" (on each row, and on each "parsed" case) are where TypeScript's
# parser puts each comment, string, regex, template and JSX text, read as a .tsx file: the parser is the lexer's
# oracle, offline. cmux-rows.json holds the rows cmux has sent to the table and that the pinned copy does not hold yet;
# a row there with "unresolved": true is one a strict lexer cannot decide, so its expected answer is "unresolved" (a
# tokenizer that scans both readings reads it as a hit).
REGEX_AFTER_TOKEN_DIR = pathlib.Path(__file__).resolve().parent / "fixtures" / "regex-after-token"
_JAVASCRIPT_LINE_TERMINATORS = "\n\r\u2028\u2029"


def _regex_after_token_cases(table: dict) -> list[tuple[str, bool, bool]]:
    """(source, hit, forks) for every row and generated case of TABLE; FORKS where the slash cannot be decided (the
    row says "unresolved", or starts with an `undecided_before` token): a strict lexer must report it unresolved,
    and the shared tokenizer keeps the union of both readings."""
    generate = table.get("generate", {})
    undecided = generate.get("undecided_before", [])
    cases = [
        (
            row["source"],
            row["hit"],
            bool(row.get("unresolved")) or any(row["source"].startswith(f"{before} /") for before in undecided),
        )
        for row in table["rows"]
    ]
    for befores, line, hit, forks in (
        (generate.get("regex_before", []), "regex_line", True, False),
        (undecided, "regex_line", True, True),
        (generate.get("division_before", []), "division_line", False, False),
        (undecided, "division_line", True, True),
    ):
        bodies = generate.get("bodies", []) if line == "regex_line" else [""]
        for before in befores:
            for body in bodies:
                cases.append((generate[line].format(before=before, body=body), hit, forks))
    return cases


def _regex_after_token_parsed_verdict(source: str, ranges: list) -> tuple[str, int]:
    """Compare the lexer's comments in SOURCE (read as .tsx) with the parser's comment RANGES, character by character
    (a line terminator inside a block comment counts as neither). ("agree", -1); ("disagree", offset) for the first
    character they read differently, when no unresolved token comes before it; or ("unresolved", offset) for the
    first token the lexer could not decide (it fails closed: what follows may be read either way)."""
    parser = bytearray(len(source))
    for kind, start, end in ranges:
        if kind == "comment":
            parser[start:end] = b"\x01" * (end - start)
    _, comments, unresolved = _lexical_positions_and_unresolved(source, ".tsx")
    first_unresolved = min(unresolved, default=len(source))
    for offset, character in enumerate(source):
        if character in _JAVASCRIPT_LINE_TERMINATORS:
            continue
        if bool(comments[offset]) != bool(parser[offset]):
            if offset < first_unresolved:
                return "disagree", offset
            break
    if unresolved:
        return "unresolved", first_unresolved
    return "agree", -1


def _regex_after_token_self_test(strict: bool = False) -> tuple[list[str], int, str]:
    """Run the lexer over the shared table and cmux's rows, strictly: each case the table decides gives its answer,
    and each it cannot decide is unresolved, never a guess. Every row with parser ranges and every "parsed" case must
    also read its comments where the parser does, or come out unresolved: a disagreement always fails, an unresolved
    one fails under STRICT. Returns the failures, the case count and a summary of the parser comparison."""
    import hashlib

    failures: list[str] = []
    shared = REGEX_AFTER_TOKEN_DIR / "regex-after-token.json"
    pin = dict(
        line.split(": ", 1)
        for line in (REGEX_AFTER_TOKEN_DIR / "regex-after-token.json.pin").read_text().splitlines()
        if line and not line.startswith("#")
    )
    digest = hashlib.sha256(shared.read_bytes()).hexdigest()
    if digest != pin.get("sha256"):
        failures.append(
            f"REGEX-AFTER-TOKEN {shared.name}: sha256 {digest} is not the pinned {pin.get('sha256')} "
            f"({pin.get('repo')}@{pin.get('commit')}:{pin.get('path')}); copy that file unchanged or re-pin it"
        )
    cases = 0
    counts = {
        group: {"agree": 0, "unresolved": 0, "disagree": 0, "skipped": 0} for group in ("rows", "parsed")
    }
    # cmux-rows.json exists only while cmux has rows the pinned copy does not hold yet.
    for path in (path for path in (shared, REGEX_AFTER_TOKEN_DIR / "cmux-rows.json") if path.exists()):
        table = json.loads(path.read_text(encoding="utf-8"))
        for source, hit, forks in _regex_after_token_cases(table):
            cases += 1
            target = source.index("echo")
            _, comments, unresolved = _lexical_positions_and_unresolved(source, ".tsx")
            if any(offset < target for offset in unresolved):
                if not forks:
                    failures.append(f"REGEX-AFTER-TOKEN {path.name}: unresolved where the table decides: {source!r}")
                continue
            if forks:
                failures.append(f"REGEX-AFTER-TOKEN {path.name}: decided where it cannot be sure: {source!r}")
            elif (not comments[target]) != hit:
                failures.append(
                    f"REGEX-AFTER-TOKEN {path.name}: the text after the slash reads as "
                    f"{'a comment' if hit else 'code'}, the table says {'code' if hit else 'a comment'}: {source!r}"
                )
        for group, entries in (("rows", table.get("rows", [])), ("parsed", table.get("parsed", []))):
            for entry in entries:
                if "ranges" not in entry:
                    # A source the parser reports a syntax error in has no ranges (nor does a row of cmux-rows.json).
                    counts[group]["skipped"] += bool(entry.get("syntax_error"))
                    continue
                cases += group == "parsed"
                verdict, offset = _regex_after_token_parsed_verdict(entry["source"], entry["ranges"])
                counts[group][verdict] += 1
                label = f"REGEX-AFTER-TOKEN {path.name} {group}" + (
                    f" ({entry['family']})" if "family" in entry else ""
                )
                if verdict == "disagree":
                    failures.append(
                        f"{label}: offset {offset} reads as "
                        f"{'code' if any(k == 'comment' and s <= offset < e for k, s, e in entry['ranges']) else 'a comment'}"
                        f", the parser says otherwise: {entry['source']!r}"
                    )
                elif verdict == "unresolved" and strict and group == "parsed":
                    failures.append(f"{label}: unresolved at offset {offset} where the parser decides: {entry['source']!r}")
    summary = "; ".join(
        f"{group} {count['agree']} agree, {count['unresolved']} unresolved, {count['disagree']} disagree"
        + (f", {count['skipped']} skipped (syntax error)" if count["skipped"] else "")
        for group, count in counts.items()
    )
    return failures, cases, summary


# The review of #41464 (F1) measured 24 generic arrows in a row past 10 s, where the base took 0.07 s.
_LOOKAHEAD_SCALING_ARROWS = 64
_LOOKAHEAD_CALLS_PER_ARROW = 2
_LOOKAHEAD_CLI_SECONDS = 10


def _lookahead_scaling_self_test() -> list[str]:
    """The type-parameter lookahead costs a bounded amount per `<`: for N = 1..64 generic arrows in a row the lexer
    runs at most 2N lookaheads (counted, never timed; the count stops at its budget, so an exponential lexer fails
    fast instead of hanging). And the CLI finishes a file of 24 or 200 of them, with its finding, within 10 s: an
    outcome (the run ends, the finding is reported), not a timing."""
    import subprocess
    import tempfile

    failures: list[str] = []
    module = sys.modules[__name__]
    original = module._javascript_angle_is_type_parameters

    class OverBudget(Exception):
        pass

    def arrows(count: int) -> str:
        return "".join(f"const f{k} = <T extends U>(x: T) => x;\n" for k in range(count))

    for count in range(1, _LOOKAHEAD_SCALING_ARROWS + 1):
        budget = _LOOKAHEAD_CALLS_PER_ARROW * count
        calls = 0

        def counted(source: str, index: int) -> Optional[bool]:
            nonlocal calls
            calls += 1
            if calls > budget:
                raise OverBudget
            return original(source, index)

        module._javascript_angle_is_type_parameters = counted
        try:
            _lexical_positions_and_unresolved(arrows(count), ".tsx")
        except OverBudget:
            failures.append(
                f"LOOKAHEAD scaling: {count} generic arrows in a row ran more than {budget} type-parameter lookaheads "
                f"({_LOOKAHEAD_CALLS_PER_ARROW} per arrow)"
            )
            break
        finally:
            module._javascript_angle_is_type_parameters = original

    for count in (24, 200):
        with tempfile.TemporaryDirectory() as tmp:
            rel = f"web/tests/arrows{count}.test.tsx"
            source = arrows(count) + _js_attribution_fixture("    const a = 1;\n")
            (pathlib.Path(tmp) / "web/tests").mkdir(parents=True)
            (pathlib.Path(tmp) / rel).write_text(source)
            want = f"{rel}:{_sleep_line(source)}: {RULE_SLEEP_THEN_ASSERT} in pane.b:"
            try:
                result = subprocess.run(
                    [sys.executable, str(pathlib.Path(__file__).resolve()), "--repo-root", tmp, "--allowlist",
                     "allow.txt", "--roots", "web/tests", "--strict"],
                    capture_output=True, text=True, timeout=_LOOKAHEAD_CLI_SECONDS, stdin=subprocess.DEVNULL,
                )
            except subprocess.TimeoutExpired:
                failures.append(
                    f"LOOKAHEAD {count} generic arrows: the CLI did not finish within {_LOOKAHEAD_CLI_SECONDS} s"
                )
                continue
            if result.returncode != 1 or want not in result.stdout:
                failures.append(
                    f"LOOKAHEAD {count} generic arrows: expected exit 1 with {want!r}, got {result.returncode}: "
                    f"{result.stdout + result.stderr!r}"
                )
    return failures


def _allowlist_self_test() -> list[str]:
    """The per-function allowlist: an entry hides its own function's findings only, and a stale one fails."""
    import contextlib
    import io
    import tempfile

    failures: list[str] = []
    source = (
        "import time\n"
        "import unittest\n"
        "class Waits(unittest.TestCase):\n"
        "    def test_listed(self):\n"
        "        time.sleep(0.5)\n"
        "        self.assertTrue(done())\n"
        "    def test_new(self):\n"
        "        time.sleep(0.5)\n"
        "        self.assertTrue(done())\n"
        "    def test_fixed(self):\n"
        "        self.assertTrue(done())\n"
    )
    swift = (
        "final class PaneTests: XCTestCase {\n"
        "    func testA() async throws {\n"
        "        Task {\n"
        "            try await Task.sleep(for: .milliseconds(5))\n"
        "            XCTAssertTrue(done)\n"
        "        }\n"
        "    }\n"
        "}\n"
    )
    script = (
        "describe('pane', () => {\n"
        "  it('draws', async () => {\n"
        "    await new Promise((r) => setTimeout(r, 200));\n"
        "    expect(drawn).toBe(true);\n"
        "  });\n"
        "});\n"
    )
    names = {
        ("tests/test_waits.py", source): {5: "Waits.test_listed", 8: "Waits.test_new"},
        ("cmuxTests/PaneTests.swift", swift): {4: "PaneTests.testA"},
        ("web/tests/pane.test.ts", script): {3: "pane.draws"},
    }
    for (rel, text), want in names.items():
        got = {f.line: f.function for f in scan_text(rel, text) if f.rule == RULE_SLEEP_THEN_ASSERT}
        if got != want:
            failures.append(f"ALLOWLIST naming {rel}: expected {want}, got {got}")

    def run(allowlist: str, *flags: str) -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "tests").mkdir()
            (root / "tests/test_waits.py").write_text(source)
            (root / "allow.txt").write_text(allowlist)
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = main(["--repo-root", tmp, "--allowlist", "allow.txt", "--strict", *flags])
            return code, out.getvalue() + err.getvalue()

    listed = f"tests/test_waits.py\tWaits.test_listed\t{RULE_SLEEP_THEN_ASSERT}\told debt\n"
    new = f"tests/test_waits.py\tWaits.test_new\t{RULE_SLEEP_THEN_ASSERT}\told debt\n"
    # 1. A per-function entry hides its function's finding only.
    code, output = run(listed)
    if code != 1 or "in Waits.test_listed" in output or "1 active finding(s), 1 allowlisted" not in output:
        failures.append(f"ALLOWLIST per-function: expected test_new active and test_listed allowlisted, got {output!r}")
    # 2. A second function of the same file is not hidden by the first one's entry (the per-file gap).
    if "tests/test_waits.py:8: sleep-then-assert in Waits.test_new" not in output:
        failures.append(f"ALLOWLIST second function: test_new's finding was hidden: {output!r}")
    code, output = run(listed + new)
    if code != 0 or "0 active finding(s), 2 allowlisted" not in output:
        failures.append(f"ALLOWLIST both listed: expected exit 0, got {code}: {output!r}")
    # 3. An entry no finding matches fails --strict as a stale entry.
    gone = f"tests/test_waits.py\tWaits.test_fixed\t{RULE_SLEEP_THEN_ASSERT}\told debt\n"
    code, output = run(listed + new + gone)
    if code != 1 or "stale entry: tests/test_waits.py Waits.test_fixed sleep-then-assert" not in output:
        failures.append(f"ALLOWLIST stale entry: expected a 'stale entry' failure, got {code}: {output!r}")
    # 4. An entry whose function the file does not declare (renamed, or a name the lexer once got wrong) fails
    # --strict as a missing function, not as a stale entry.
    renamed = f"tests/test_waits.py\tWaits.test_renamed\t{RULE_SLEEP_THEN_ASSERT}\told debt\n"
    code, output = run(listed + new + renamed)
    if (
        code != 1
        or "missing function: tests/test_waits.py declares no Waits.test_renamed" not in output
        or "stale entry" in output
    ):
        failures.append(f"ALLOWLIST missing function: expected a 'missing function' failure, got {code}: {output!r}")
    # A class the file declares is a function name an entry may use; <module> always is.
    for declared in ("Waits", MODULE_SCOPE):
        entry = f"tests/test_waits.py\t{declared}\t{RULE_SLEEP_THEN_ASSERT}\told debt\n"
        code, output = run(listed + new + entry)
        if "missing function:" in output or "stale entry:" not in output:
            failures.append(f"ALLOWLIST declared {declared}: expected only a stale entry, got {code}: {output!r}")
    # 5. An old per-file entry is refused, so no entry hides a whole file again.
    code, output = run(f"tests/test_waits.py\t{RULE_SLEEP_THEN_ASSERT}\told debt\n")
    if code != 2 or "per-file entry" not in output:
        failures.append(f"ALLOWLIST per-file entry: expected it refused, got {code}: {output!r}")
    return failures


def _self_test(strict: bool = False) -> int:
    # (filename, source, expected rules present, rules that must NOT be present)
    positives: list[tuple[str, str, set[str]]] = [
        # cmux#41466: a 50 ms tag life on the real clock, waited out by a loop on that clock.
        (
            "cmux-tui/crates/acpmux/src/chats/activity_tests.rs",
            (
                "#[test]\n"
                "fn activity_batch_does_not_keep_expired_parent_relationship() {\n"
                "    let expires = crate::store::now_ms() + 50;\n"
                "    let hub = make_hub(expires);\n"
                "    assert_eq!(decorate(&hub)[\"parent\"], \"claude-code:root\");\n"
                "    while crate::store::now_ms() < expires {\n"
                "        std::thread::yield_now();\n"
                "    }\n"
                "    assert_eq!(decorate(&hub)[\"parent\"], Value::Null);\n"
                "}\n"
            ),
            {RULE_WALL_CLOCK_EXPIRY},
        ),
        # The same, waited out by a sleep at the test's own level, in a #[cfg(test)] module.
        (
            "cmux-tui/crates/acpmux/src/server/windows.rs",
            (
                "fn product() {}\n"
                "#[cfg(test)]\n"
                "mod tests {\n"
                "    #[tokio::test(flavor = \"multi_thread\")]\n"
                "    async fn an_archive_that_lapses() {\n"
                "        let soon = crate::store::now_ms() + 400;\n"
                "        archive(soon);\n"
                "        tokio::time::sleep(Duration::from_millis(600)).await;\n"
                "        assert!(folded());\n"
                "    }\n"
                "}\n"
            ),
            {RULE_WALL_CLOCK_EXPIRY},
        ),
        # cmux#41466: a held flock freed only by a close, then probed at once.
        (
            "cmux-tui/crates/acpmux/src/agent_host/wait.rs",
            (
                "#[cfg(all(test, unix))]\n"
                "mod dead_now_tests {\n"
                "    #[test]\n"
                "    fn a_free_lock_is_a_dead_host() {\n"
                "        let host = std::fs::File::create(&path).unwrap();\n"
                "        assert_eq!(unsafe { libc::flock(host.as_raw_fd(), libc::LOCK_EX) }, 0);\n"
                "        drop(host);\n"
                "        assert!(dead_now_in(&dirs, \"s1\", \"n1\"), \"a free lock is a dead host\");\n"
                "    }\n"
                "}\n"
            ),
            {RULE_FLOCK_RELEASED_BY_CLOSE},
        ),
        # A program this test process wrote, then ran (ETXTBSY when another thread forks meanwhile).
        (
            "cmux-tui/crates/acpmux/src/agent_host/tree.rs",
            (
                "#[cfg(test)]\n"
                "mod census_tests {\n"
                "    #[test]\n"
                "    fn exe_still_names_a_replaced_program() {\n"
                "        let program = dir.join(\"server\");\n"
                "        std::fs::copy(\"/bin/sleep\", &program).unwrap();\n"
                "        let mut child = std::process::Command::new(&program).arg(\"30\").spawn().unwrap();\n"
                "    }\n"
                "}\n"
            ),
            {RULE_EXEC_OF_FILE_WRITTEN_IN_PROCESS},
        ),
        # A temp git repo with git's detached auto maintenance still on (the Errno 39 '.git' race).
        (
            "tests/git_temp_repo.py",
            "import tempfile\nd = tempfile.TemporaryDirectory()\n"
            "subprocess.run(['git', '-C', d.name, 'init', '-q'])\nsubprocess.run(['git', '-C', d.name, 'commit', '-qm', 'x'])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        (
            "tests/git_temp_repo_shell_string.py",
            "import tempfile\nd = tempfile.mkdtemp()\nsubprocess.run(f'git -C {d} init -q', shell=True)\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        (
            "scripts/cmux-next/tests/repo.test.sh",
            'd=$(mktemp -d)\ngit -C "$d" -c user.name=t commit -qm x\n',
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        # A child env built from scratch drops the opt-out the helper put in os.environ (cmux#40871 F2).
        (
            "tests/git_env_scratch.py",
            "import tempfile\nimport git_fixture_env\nd = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n"
            "env = {'PATH': '/usr/bin:/bin', 'HOME': d}\nsubprocess.run(['git', 'commit'], env=env)\n",
            {RULE_GIT_FIXTURE_ENV_DROPPED},
        ),
        # Filtering GIT_* out of os.environ drops GIT_CONFIG_COUNT with it (Sandbox.env, the compile-trailer test).
        (
            "tests/git_env_filtered.py",
            "import tempfile\nimport git_fixture_env\nd = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n"
            "class T:\n    def setUp(self):\n"
            "        self.env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}\n",
            {RULE_GIT_FIXTURE_ENV_DROPPED},
        ),
        # An env= keyword with a whole PATH and nothing inherited.
        (
            "tests/git_env_keyword.py",
            "import tempfile\nimport git_fixture_env\nd = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n"
            "subprocess.run(['git', 'fetch'], cwd=d, env={'PATH': os.environ['PATH'], 'GIT_DIR': d})\n",
            {RULE_GIT_FIXTURE_ENV_DROPPED},
        ),
        # A fixed name in the shared temp folder: another user can plant it first (cmux#40871 Codex F1).
        (
            "scripts/cmux-next/tests/lib/fixture.sh",
            '_global="${TMPDIR:-/tmp}/cmux-git-fixture-$(id -u)-v1.gitconfig"\nprintf x >"$_global"\n',
            {RULE_PREDICTABLE_TMP_PATH},
        ),
        (
            "tests/tmp_gettempdir.py",
            "import os, tempfile\nstate = os.path.join(tempfile.gettempdir(), 'cmux-state.json')\n",
            {RULE_PREDICTABLE_TMP_PATH},
        ),
        (
            "scripts/git-hooks/pre-push",
            '#!/bin/bash\n# runs the gate\nrun_gate >/tmp/cmux-pre-push.log 2>&1\n',
            {RULE_PREDICTABLE_TMP_PATH},
        ),
        (
            "tests/tmp_open_literal.py",
            "with open('/tmp/cmux-fixture.json', 'w') as handle:\n    handle.write('{}')\n",
            {RULE_PREDICTABLE_TMP_PATH},
        ),
        # A bare remote made with plain git: receive-pack runs with GIT_CONFIG_COUNT cleared (cmux#40871 F3).
        (
            "tests/git_bare_argv.py",
            "import tempfile\nimport git_fixture_env\nd = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n"
            "subprocess.run(['git', 'init', '-q', '--bare', str(remote)], check=True)\n",
            {RULE_GIT_BARE_REPO_UNMANAGED},
        ),
        # A mirror clone through a wrapper, its flag on the next line.
        (
            "tests/git_mirror_wrapped.py",
            "import tempfile\nimport git_fixture_env\nd = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n"
            "git(root, 'clone', '-q',\n    '--mirror', str(src), str(dest))\n",
            {RULE_GIT_BARE_REPO_UNMANAGED},
        ),
        (
            "scripts/cmux-next/tests/bare.test.sh",
            'source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"\nd=$(mktemp -d)\ngit_q clone --bare "$d/src" "$d/o.git"\n',
            {RULE_GIT_BARE_REPO_UNMANAGED},
        ),
        # An EXIT trap that restores the status with errexit on, or cleans up after re-raising (cmux#41195 F1).
        (
            "scripts/cmux-next/tests/reraise_subshell.test.sh",
            "set -euo pipefail\ntmp=$(mktemp -d)\ntrap 's=$?; (exit \"$s\"); rm -rf \"$tmp\"' EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/lib/reraise_variable.sh",
            "_t='_s=$?; _remove_dir; (exit \"$_s\"); eval \"$caller\"'\nbuiltin trap -- \"$_t\" EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/reraise_function.test.sh",
            "tmp=$(mktemp -d)\ncleanup() {\n  local s=$?\n  exit \"$s\"\n  rm -rf \"$tmp\"\n}\ntrap cleanup EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/reraise_status_call.test.sh",
            "set -e\ntmp=$(mktemp -d)\nkeep_status() { return \"$1\"; }\n"
            "trap 's=$?; keep_status \"$s\"; rm -rf \"$tmp\"' EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        # A test that writes with git and never loads the helper: an inherited GIT_DIR takes the commit.
        (
            "tests/git_write_plain.py",
            "import subprocess\nsubprocess.run(['git', '-C', repo, 'commit', '-qm', 'x'], check=True)\n",
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "scripts/ci/tests/git_write_plain.test.sh",
            'w=$(mktemp -d)\ngit -C "$w" init -q && git -C "$w" commit -q --allow-empty -m x\n',
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "tests/git_write_wrapper.py",
            "import subprocess\ndef run_git(*a):\n    return subprocess.run(['git', *a], check=True)\n\n\n\n\n"
            "run_git('-C', repo, 'commit', '-qm', 'x')\n",
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "tests/git_write_comment_only.py",
            "import subprocess\n# uses git_fixture_env somewhere\nsubprocess.run(['git', 'init', d], check=True)\n",
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "tests/git_write_hand_opt_out.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', '-c', 'maintenance.auto=false', 'init', d], check=True)\n",
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # Only text names the helper: a string, a docstring, an echo, a heredoc or an inline comment does not load it,
        # so none of them may suppress the rule (Codex F2 on cmux#41447).
        (
            "tests/git_write_string_names_helper.py",
            "import subprocess\nHINT = 'load tests/git_fixture_env.py first'\n"
            "subprocess.run(['git', 'init', d], check=True)\n",
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "tests/git_write_docstring_names_helper.py",
            '"""Like the tests that import git_fixture_env."""\nimport subprocess\n'
            "subprocess.run(['git', 'init', d], check=True)\n",
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "tests/git_write_call_string_names_helper.py",
            "import subprocess\nprint('git_fixture_env is not loaded')\n"
            "subprocess.run(['git', 'init', d], check=True)\n",
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "scripts/ci/tests/git_write_echo_names_helper.test.sh",
            'echo "run: source lib/git-fixture.sh first"\nw=$(mktemp -d)\ngit -C "$w" init -q\n',
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "scripts/ci/tests/git_write_heredoc_names_helper.test.sh",
            "w=$(mktemp -d)\ncat >\"$w/child.sh\" <<'EOF'\nsource lib/git-fixture.sh\nEOF\ngit -C \"$w\" init -q\n",
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "scripts/ci/tests/git_write_assigned_string_names_helper.test.sh",
            "hint='. lib/git-fixture.sh'\nw=$(mktemp -d)\ngit -C \"$w\" init -q\n",
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # The same text match let a comment or a string turn git-temp-repo-maintenance off.
        (
            "tests/temp_repo_comment_names_helper.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()  # unlike git_fixture_env users\n"
            "subprocess.run(['git', '-C', d, 'init'])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "scripts/ci/tests/temp_repo_string_names_helper.test.sh",
            'echo "see git-fixture.sh"\nd=$(mktemp -d)\ngit -C "$d" init -q\n',
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # An EXIT action the rule did not read: an assignment on the trap's own line, a double-quoted one, a
        # git_fixture_trap_exit of a variable, a double-quoted text or a function name, and an action it cannot
        # resolve at all (Codex F1 on cmux#41677). Each re-raises before its cleanup.
        (
            "scripts/cmux-next/tests/reraise_inline_assign.test.sh",
            "set -e\ntmp=$(mktemp -d)\na='s=$?; (exit \"$s\"); rm -rf \"$tmp\"'; trap \"$a\" EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/reraise_double_quoted_assign.test.sh",
            "set -e\ntmp=$(mktemp -d)\na=\"s=\\$?; (exit \\\"\\$s\\\"); rm -rf $tmp\"\ntrap \"$a\" EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/reraise_fixture_variable.test.sh",
            "set -e\ntmp=$(mktemp -d)\na='s=$?; (exit \"$s\"); rm -rf \"$tmp\"'\ngit_fixture_trap_exit \"$a\"\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/reraise_fixture_double_quoted.test.sh",
            "set -e\ntmp=$(mktemp -d)\ngit_fixture_trap_exit \"s=\\$?; (exit \\\"\\$s\\\"); rm -rf $tmp\"\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/reraise_fixture_function.test.sh",
            "tmp=$(mktemp -d)\ncleanup() {\n  local s=$?\n  exit \"$s\"\n  rm -rf \"$tmp\"\n}\ngit_fixture_trap_exit cleanup\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/reraise_unresolved.test.sh",
            "set -e\ntmp=$(mktemp -d)\ntrap \"$CLEANUP_ACTION\" EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/reraise_substituted.test.sh",
            "set -e\na=$(make_action)\ngit_fixture_trap_exit \"$a\"\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        # The git-fixture rules read shell through tests/shell_tree.py, not regexes over text ("the git-fixture lints
        # match text, not shell structure", review of cmux#41794). Each row passed at that head.
        # F2: a trap's "$a" takes a's value when the trap runs, so a later assignment on the same line is not its action.
        (
            "scripts/cmux-next/tests/reraise_assign_after_trap.test.sh",
            "set -e\ntmp=$(mktemp -d)\na='s=$?; (exit \"$s\"); rm -rf \"$tmp\"'; trap \"$a\" EXIT; a='rm -rf \"$tmp\"'\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        # F3: a function name in any quoting, or through a variable, runs that function.
        (
            "scripts/cmux-next/tests/reraise_function_single_quoted.test.sh",
            "tmp=$(mktemp -d)\ncleanup() {\n  local s=$?\n  exit \"$s\"\n  rm -rf \"$tmp\"\n}\ntrap 'cleanup' EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/reraise_function_double_quoted.test.sh",
            "tmp=$(mktemp -d)\ncleanup() {\n  local s=$?\n  exit \"$s\"\n  rm -rf \"$tmp\"\n}\ntrap \"cleanup\" EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/cmux-next/tests/reraise_function_variable.test.sh",
            "tmp=$(mktemp -d)\ncleanup() {\n  local s=$?\n  exit \"$s\"\n  rm -rf \"$tmp\"\n}\na=cleanup; trap \"$a\" EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        # F1: json.loads is no loader; only the stdlib loaders and a function of the file's own that calls one are.
        (
            "tests/temp_repo_json_loads_names_helper.py",
            "import json, subprocess, tempfile\nflag = json.loads('\"git_fixture_env\"')\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', '-C', d, 'init'])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # A source after `then` that is echo's argument, and a source inside a here-document whose delimiter the old
        # regex could not read ('END-TEXT', \EOF), load nothing.
        (
            "scripts/ci/tests/temp_repo_echo_then_source.test.sh",
            "echo then source lib/git-fixture.sh\nw=$(mktemp -d)\ngit -C \"$w\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "scripts/ci/tests/temp_repo_heredoc_dash_delimiter.test.sh",
            "w=$(mktemp -d)\ncat >\"$w/c.sh\" <<'END-TEXT'\nsource lib/git-fixture.sh\nEND-TEXT\ngit -C \"$w\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "scripts/ci/tests/temp_repo_heredoc_escaped_delimiter.test.sh",
            "w=$(mktemp -d)\ncat >\"$w/c.sh\" <<\\EOF\nsource lib/git-fixture.sh\nEOF\ngit -C \"$w\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # maintenance.auto named in a string or an echo turns nothing off: only git's own -c or config does.
        (
            "tests/temp_repo_string_names_opt_out.py",
            "import subprocess, tempfile\nHINT = 'set maintenance.auto yourself'\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', '-C', d, 'init'])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "scripts/ci/tests/temp_repo_echo_names_opt_out.test.sh",
            "echo 'maintenance.auto is on'\nd=$(mktemp -d)\ngit -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # #41794 review F1: a call whose name merely contains "load" (download, payload) is no loader.
        (
            "tests/temp_repo_download_names_helper.py",
            "import subprocess, tempfile\ndownload('git_fixture_env docs')\npayload('git_fixture_env')\n"
            "d = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # #41794 review F2: a string literal never turns the opt-out on, even one that reads as the git command
        # (a docstring, a print, an echo); only a string a shell runs does.
        (
            "scripts/ci/temp_repo_docstring_opt_out.py",
            "\"\"\"git -c maintenance.auto=false init\"\"\"\nimport subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', '-C', d, 'init'])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        (
            "scripts/ci/temp_repo_printed_opt_out.py",
            "import subprocess, tempfile\nprint('git -c maintenance.auto=false init')\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', '-C', d, 'init'])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        (
            "scripts/ci/tests/temp_repo_echo_opt_out_value.test.sh",
            "echo maintenance.auto=false\nd=$(mktemp -d)\ngit -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # Sweep of the same class: a spread is the parent's environment only when it resolves to os.environ (or a
        # fixture env), not because its name holds "env"; a helper's name in a string is no helper call.
        (
            "scripts/ci/env_spread_named_env.py",
            "import subprocess, tempfile\npayload_env_docs = {'X': '1'}\nd = tempfile.mkdtemp()\n"
            "env = {'PATH': '/bin', **payload_env_docs}\n"
            "subprocess.run(['git', '-c', 'maintenance.auto=false', 'init', d], env=env)\n",
            {RULE_GIT_FIXTURE_ENV_DROPPED},
        ),
        # A caller's keyword arguments (**env) are a few variables, not the parent's environment.
        (
            "scripts/ci/env_spread_kwargs.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\ndef run(**env):\n"
            "    return subprocess.run(['git', '-c', 'maintenance.auto=false', 'init', d], env={'PATH': '/bin', **env})\n",
            {RULE_GIT_FIXTURE_ENV_DROPPED},
        ),
        (
            "scripts/ci/bare_repo_name_in_string.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', '-c', 'maintenance.auto=false', 'init', '--bare', d]); print('use init_repo')\n",
            {RULE_GIT_BARE_REPO_UNMANAGED},
        ),
        # An opt-out counts only where the parser shows it runs (#41835 review F1-F3, hq#9831 review F1-F3).
        # 41835 F1: a string or argv list nobody runs is no git call, and a print's arguments are no git argv.
        (
            "scripts/ci/temp_repo_unused_hint_argv.py",
            "import subprocess, tempfile\nHINT = 'git -c maintenance.auto=false init'\n"
            "ARGV = ['git', '-c', 'maintenance.auto=false', 'init']\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', 'init', d])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        # A call that is not git, given maintenance.auto and false, sets nothing for git.
        (
            "scripts/ci/temp_repo_set_option_names_opt_out.py",
            "import subprocess, tempfile\nset_option('maintenance.auto', 'false')\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', 'init', d])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        # An argv that names itself (`cmd = [*cmd, ...]`) is read once, not followed forever.
        (
            "scripts/ci/temp_repo_self_splicing_argv.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\ndef run(args):\n    args = [*args, 'init', d]\n"
            "    subprocess.run(['git', *args])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        (
            "scripts/ci/temp_repo_print_config_args.py",
            "import subprocess, tempfile\nprint('maintenance.auto', 'false')\nprint('-c', 'maintenance.auto=false')\n"
            "d = tempfile.mkdtemp()\nsubprocess.run(['git', 'init', d])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        # 41835 F2: GIT_CONFIG_KEY_<n>=maintenance.auto turns nothing off unless GIT_CONFIG_VALUE_<n> is false.
        (
            "scripts/ci/tests/temp_repo_config_value_true.test.sh",
            "d=$(mktemp -d)\nGIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=true git -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "scripts/ci/temp_repo_config_value_true.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "env = {'GIT_CONFIG_COUNT': '1', 'GIT_CONFIG_KEY_0': 'maintenance.auto', 'GIT_CONFIG_VALUE_0': 'true'}\n"
            "subprocess.run(['git', 'init', d], env=env)\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        # 41835 F3: a function's body runs where it is called; one nobody calls changes no trap state and loads nothing.
        (
            "scripts/cmux-next/tests/reraise_never_called_function.test.sh",
            "tmp=$(mktemp -d)\na='s=$?; (exit \"$s\"); rm -rf \"$tmp\"'\nnever() {\n  a='rm -rf \"$tmp\"'\n}\n"
            "trap \"$a\" EXIT\n",
            {RULE_EXIT_TRAP_RERAISE_ORDER},
        ),
        (
            "scripts/ci/tests/temp_repo_source_in_uncalled_function.test.sh",
            "setup() {\n  source scripts/cmux-next/tests/lib/git-fixture.sh\n}\nd=$(mktemp -d)\ngit -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # hq#9831 F1: env runs a program, and no program is called source (exit 127): nothing is loaded.
        (
            "scripts/ci/tests/temp_repo_env_source.test.sh",
            "env source scripts/cmux-next/tests/lib/git-fixture.sh || true\nd=$(mktemp -d)\ngit -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # hq#9831 F2: an echo's argument is no assignment, whatever it reads.
        (
            "scripts/ci/tests/temp_repo_echo_config_key.test.sh",
            "echo GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false\nd=$(mktemp -d)\ngit -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # An opt-out or a load counts by whether and when it runs, not by where it sits in the text (reviews of
        # #41891 F1-F3 and hq#9863 F1-F5).
        # #41891 F1: a Python function nobody calls runs nothing: its opt-out and its load count for nothing.
        (
            "tests/temp_repo_opt_out_in_uncalled_function.py",
            "import importlib.util, subprocess, tempfile\nd = tempfile.mkdtemp()\ndef never():\n"
            "    subprocess.run(['git', '-c', 'maintenance.auto=false', 'init', d])\n"
            "    importlib.util.spec_from_file_location('git_fixture_env', 'tests/git_fixture_env.py')\n"
            "subprocess.run(['git', 'init', d])\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # #41891 F2 (hq#9863 F3): `function NAME {` is a definition; its body runs only when called.
        (
            "scripts/ci/tests/temp_repo_source_in_uncalled_function_keyword.test.sh",
            "function setup {\n  source scripts/cmux-next/tests/lib/git-fixture.sh\n}\nd=$(mktemp -d)\ngit -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        (
            "scripts/ci/tests/temp_repo_source_in_uncalled_function_keyword_line.test.sh",
            "function setup { source scripts/cmux-next/tests/lib/git-fixture.sh; }\nd=$(mktemp -d)\ngit -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # hq#9863 F1: env runs a program from PATH, never a shell function.
        (
            "scripts/ci/tests/temp_repo_env_calls_function.test.sh",
            "setup() {\n  source scripts/cmux-next/tests/lib/git-fixture.sh\n}\nenv setup || true\nd=$(mktemp -d)\n"
            "git -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # hq#9863 F2: a call before the definition runs nothing (command not found).
        (
            "scripts/ci/tests/temp_repo_call_before_definition.test.sh",
            "setup || true\nsetup() {\n  source scripts/cmux-next/tests/lib/git-fixture.sh\n}\nd=$(mktemp -d)\n"
            "git -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE, RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # #41891 F3: local, declare, readonly and typeset export nothing, and a pair exported after the last git
        # command reaches no git.
        (
            "scripts/ci/tests/temp_repo_local_config_pair.test.sh",
            "f() {\n  local GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false\n}\nf\n"
            "d=$(mktemp -d)\ngit -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        (
            "scripts/ci/tests/temp_repo_declare_config_pair.test.sh",
            "declare GIT_CONFIG_COUNT=1\nreadonly GIT_CONFIG_KEY_0=maintenance.auto\ntypeset GIT_CONFIG_VALUE_0=false\n"
            "d=$(mktemp -d)\ngit -C \"$d\" init -q\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        (
            "scripts/ci/tests/temp_repo_config_pair_after_git.test.sh",
            "d=$(mktemp -d)\ngit -C \"$d\" init -q\n"
            "export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false\n",
            {RULE_GIT_TEMP_REPO_MAINTENANCE},
        ),
        # A child script that loads the helper covers its own span, not the rest of its physical line.
        (
            "tests/git_write_beside_child_script.py",
            "import subprocess\nCHILD = 'source lib/git-fixture.sh; git init \"$1\"'; "
            "subprocess.run(['git', 'init', d], check=True)\n",
            {RULE_GIT_WRITE_WITHOUT_FIXTURE},
        ),
        # A trap after the source on the source's own line replaces the helper's trap too.
        (
            "scripts/cmux-next/tests/trap_after_on_source_line.test.sh",
            'tmp=$(mktemp -d)\nsource "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"; trap \'rm -rf "$tmp"\' EXIT\n',
            {RULE_GIT_FIXTURE_EXIT_TRAP},
        ),
        # An EXIT trap after sourcing the helper replaces its cleanup: the GIT_CONFIG_GLOBAL folder leaks (cmux#40939 F2).
        (
            "scripts/cmux-next/tests/trap_after.test.sh",
            'source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"\ntmp=$(mktemp -d)\ntrap \'rm -rf "$tmp"\' EXIT\n',
            {RULE_GIT_FIXTURE_EXIT_TRAP},
        ),
        (
            "scripts/cmux-next/tests/trap_after_dirname.test.sh",
            'source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # opt out\ntmp=$(mktemp -d)\ntrap \'rm -rf "$tmp"\' EXIT\n',
            {RULE_GIT_FIXTURE_EXIT_TRAP},
        ),
        (
            "tests/trap_after_word.sh",
            '. "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"\ncleanup() { rm -rf "$T"; }\nT=$(mktemp -d); trap cleanup EXIT INT\n',
            {RULE_GIT_FIXTURE_EXIT_TRAP},
        ),
        # A measured duration read with a string key is still code's data, not an assertion message.
        (
            "tests/string_key_duration.py",
            'stats = probe()\nassert stats["elapsed_ms"] < 500\n',
            {RULE_ASSERT_ON_DURATION},
        ),
        (
            "cmuxTests/string_key_duration.swift",
            '#expect(metrics["elapsed"]! < 5)\n',
            {RULE_ASSERT_ON_DURATION},
        ),
        (
            "cmuxTests/a.swift",
            "let elapsed = end - start\nXCTAssertLessThan(elapsedMs, 250)\n",
            {RULE_ASSERT_ON_DURATION},
        ),
        # A Swift clock reading against a Duration literal: RetryButtonHoldTests asserted a 150 ms answer
        # returned in under 1 s of ContinuousClock time and failed at 1.29 s on a loaded simulator.
        (
            "cmux-next-ios/CmuxMobileKit/Tests/KitTests/hold.swift",
            "#expect(clock.now - start < .milliseconds(1000))\n",
            {RULE_ASSERT_ON_DURATION},
        ),
        (
            "cmuxTests/duration_literal_first.swift",
            "#expect(.seconds(5) > clock.now - start)\n",
            {RULE_ASSERT_ON_DURATION},
        ),
        (
            "tests/b.py",
            "elapsed_ms = (time.perf_counter() - t0) * 1000\nassert elapsed_ms < 50\n",
            {RULE_ASSERT_ON_DURATION},
        ),
        # A clock difference stored in a name the token list does not know, then bounded on a later line
        # (cmux#41236: test_base_red_excuse.py's `took` failed its 0.5 s bound under host load).
        (
            "tests/duration_through_name.py",
            (
                "class T(unittest.TestCase):\n"
                "    def test_linear(self):\n"
                "        started = time.perf_counter()\n"
                "        owned = place(job)\n"
                "        took = time.perf_counter() - started\n"
                "        with self.subTest(shape=label):\n"
                "            self.assertLess(took, 0.5, f\"place took {took:.2f} s\")\n"
            ),
            {RULE_ASSERT_ON_DURATION},
        ),
        # Two clock readings, the difference taken from their names.
        (
            "tests/duration_end_minus_start.py",
            (
                "def test_fast():\n"
                "    began = time.monotonic()\n"
                "    run()\n"
                "    done = time.monotonic()\n"
                "    spent = done - began\n"
                "    assert spent < 2\n"
            ),
            {RULE_ASSERT_ON_DURATION},
        ),
        (
            "cmuxTests/duration_through_name.swift",
            (
                "    func testFast() async {\n"
                "        let start = clock.now\n"
                "        await model.load()\n"
                "        let took = clock.now - start\n"
                "        XCTAssertLessThan(took, .seconds(1))\n"
                "    }\n"
            ),
            {RULE_ASSERT_ON_DURATION},
        ),
        (
            "cmuxTests/duration_interval_name.swift",
            (
                "    func testFast() {\n"
                "        let t0 = Date()\n"
                "        model.load()\n"
                "        let spent = Date().timeIntervalSince(t0)\n"
                "        XCTAssertLessThan(spent, 0.25)\n"
                "    }\n"
            ),
            {RULE_ASSERT_ON_DURATION},
        ),
        # An absolute bound on a timing taken in an enclosing block, asserted in a nested one (a closure, an `if`,
        # a `for`): the name resolves through every visible scope, not only the innermost.
        (
            "web/tests/duration_outer_timing_nested_block.test.ts",
            (
                "it('loads fast', async () => {\n"
                "  const started = performance.now();\n"
                "  await load();\n"
                "  const took = performance.now() - started;\n"
                "  for (const row of rows) {\n"
                "    expect(took).toBeLessThan(500);\n"
                "  }\n"
                "});\n"
            ),
            {RULE_ASSERT_ON_DURATION},
        ),
        (
            "cmuxTests/duration_outer_timing_nested_block.swift",
            (
                "    func testFast() async {\n"
                "        let start = ContinuousClock.now\n"
                "        await model.load()\n"
                "        let took = ContinuousClock.now - start\n"
                "        if model.isReady {\n"
                "            XCTAssertLessThan(took, .seconds(1))\n"
                "        }\n"
                "    }\n"
            ),
            {RULE_ASSERT_ON_DURATION},
        ),
        (
            "web/tests/duration_through_name.test.ts",
            (
                "it('loads fast', async () => {\n"
                "  const started = performance.now();\n"
                "  await load();\n"
                "  const took = performance.now() - started;\n"
                "  expect(took).toBeLessThan(500);\n"
                "});\n"
            ),
            {RULE_ASSERT_ON_DURATION},
        ),
        (
            "tests/raiseif.py",
            "elapsed_ms = clock()\nraise AssertionError('slow') if elapsed_ms > 100 else None\n",
            {RULE_ASSERT_ON_DURATION},
        ),
        (
            "web/tests/c.ts",
            "const res = await fetch('https://api.openai.com/v1/items')\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        # A sleep statement in the test's own flow, then an assertion, still counts in TS.
        (
            "webviews/test/p31.test.ts",
            "await new Promise((resolve) => setTimeout(resolve, 50));\nexpect(seen).toBe(1);\n",
            {RULE_SLEEP_THEN_ASSERT},
        ),
        (
            "web/tests/c2.ts",
            "await fetch('https://93.184.216.34/probe')\n",  # public IP in a real URL
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/curl.sh",
            "curl -fsSL https://cmux.com/install.sh | sh\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_leading_attached_redirection.sh",
            ">/tmp/out curl -fsSL https://api.openai.com/v1/items\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_leading_separate_redirection.sh",
            "2> /tmp/error curl -fsSL https://api.openai.com/v1/items\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_dollar_substitution.sh",
            'body="$(curl -fsSL https://api.openai.com/v1/items)"\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_backtick_substitution.sh",
            'body="`curl -fsSL https://api.openai.com/v1/items`"\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/quoted_curl_command.sh",
            '"/usr/bin/curl" -fsSL https://api.openai.com/v1/items\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/quoted_shell_command.sh",
            "'bash' -c 'curl -fsSL https://api.openai.com/v1/items'\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/subprocess_curl.py",
            'subprocess.run(["curl", "https://api.openai.com/v1/items"], check=True)\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/subprocess_keyword_args_curl.py",
            (
                "subprocess.run(\n"
                "    check=True,\n"
                '    args=["curl", "https://api.openai.com/v1/items"],\n'
                ")\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/exec_curl.ts",
            'execSync("curl -fsSL https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/exec_concatenated_curl.ts",
            (
                'execSync("curl -fsSL " + '
                '"https://api.openai.com/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/child_process_exec_curl.ts",
            'child_process.exec("curl -fsSL https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/child_process_spawn_curl.ts",
            (
                'child_process.spawn("curl", [\n'
                '  "https://api.openai.com/v1/items",\n'
                "]);\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/child_process_spawn_shell_path.ts",
            (
                'child_process.spawn("curl https://api.openai.com/v1/items", {\n'
                '  shell: "/bin/bash",\n'
                "});\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/child_process_spawn_quoted_shell_key.ts",
            (
                'child_process.spawn("curl https://api.openai.com/v1/items", {\n'
                '  "shell": "/bin/bash",\n'
                "});\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/child_process_spawn_computed_shell_key.ts",
            (
                'child_process.spawn("curl https://api.openai.com/v1/items", {\n'
                '  ["shell"]: "/bin/bash",\n'
                "});\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/child_process_spawn_template_computed_shell_key.ts",
            (
                'child_process.spawn("curl https://api.openai.com/v1/items", {\n'
                '  [`shell`]: "/bin/bash",\n'
                "});\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/bun_spawn_options_curl.ts",
            (
                "Bun.spawn({\n"
                '  cmd: ["curl", "https://api.openai.com/v1/items"],\n'
                '  stdout: "pipe",\n'
                "});\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/bun_spawn_quoted_cmd_key.ts",
            (
                "Bun.spawn({\n"
                '  "cmd": ["curl", "https://api.openai.com/v1/items"],\n'
                "});\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/bun_spawn_computed_cmd_key.ts",
            (
                "Bun.spawn({\n"
                '  ["cmd"]: ["curl", "https://api.openai.com/v1/items"],\n'
                "});\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/bun_spawn_template_computed_cmd_key.ts",
            (
                "Bun.spawn({\n"
                '  [`cmd`]: ["curl", "https://api.openai.com/v1/items"],\n'
                "});\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/os_popen_curl.py",
            'os.popen("curl -fsSL https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/getoutput_curl.py",
            'subprocess.getoutput("curl -fsSL https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/getoutput_keyword_curl.py",
            'subprocess.getoutput(cmd="curl -fsSL https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/getstatusoutput_curl.py",
            'subprocess.getstatusoutput("curl -fsSL https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/exec_file_curl.ts",
            'execFile("curl", ["https://api.openai.com/v1/items"], callback)\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/subprocess_shell_curl.py",
            'subprocess.run("curl https://api.openai.com/v1/items", shell=True)\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/subprocess_shell_concatenated_curl.py",
            'subprocess.run("curl -fsSL " + "https://api.openai.com/v1/items", shell=True)\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/subprocess_shell_truthy_integer.py",
            'subprocess.run("curl https://api.openai.com/v1/items", shell=1)\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/template_interpolation_fetch.ts",
            'const result = `${await fetch("https://api.openai.com/v1/items")}`;\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "cmuxTests/swift_interpolation_fetch.swift",
            (
                'let value = "\\(try await fetch('
                '\"https://api.openai.com/v1/items\"))"\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "cmuxTests/swift_raw_interpolation_fetch.swift",
            (
                'let value = #"\\#(try await fetch('
                '"https://api.openai.com/v1/items"))"#\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/backtick_url_then_fetch.ts",
            (
                "const docs = `https://cmux.com`;\n"
                'const result = await fetch("https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/block_comment_then_fetch.ts",
            (
                "/* Don't call production from fixture helpers. */\n"
                'const result = await fetch("https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/regex_quote_then_fetch.ts",
            (
                'const quoted = /"/;\n'
                'await fetch("https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/regex_character_class_then_fetch.ts",
            (
                'const quoted = /["/]/;\n'
                'await fetch("https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/regex_escape_then_fetch.ts",
            (
                'const escaped = /\\/"/;\n'
                'await fetch("https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/template_regex_then_fetch.ts",
            (
                'const matched = `${/"/.test(value)}`;\n'
                'await fetch("https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/return_regex_then_fetch.ts",
            (
                'function quoted() { return /"/; }\n'
                'await fetch("https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/division_then_fetch.ts",
            (
                "const ratio = total / divisor;\n"
                'await fetch("https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/fstring_network.py",
            'payload = f"{requests.get(\'https://api.openai.com/v1/items\')}"\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_command_network.sh",
            'bash -c "curl -fsSL https://api.openai.com/v1/items"\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/python_command_network.sh",
            (
                "python3 -c 'requests.get(\"https://api.openai.com/v1/items\")'\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_attached_command_network.sh",
            "bash -c'curl -fsSL https://api.openai.com/v1/items'\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/node_command_network.sh",
            (
                "node -e 'fetch(\"https://api.openai.com/v1/items\")'\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/python_attached_command_network.py",
            'subprocess.run(["python3", "-c\'requests.get(\\\'https://api.openai.com/v1/items\\\')\'"])\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/timeout_curl.sh",
            "timeout 10 curl -fsSL https://api.openai.com/v1/items\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/timeout_option_curl.sh",
            (
                "timeout -k 2 --signal=TERM 10 "
                "curl -fsSL https://api.openai.com/v1/items\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/sudo_curl.sh",
            "sudo curl -fsSL https://api.openai.com/v1/items\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/nested_sudo_timeout_curl.sh",
            (
                "sudo -u root timeout --kill-after=2 10 "
                "curl -fsSL https://api.openai.com/v1/items\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/subprocess_argv_sudo_curl.py",
            (
                'subprocess.run(["sudo", "-u", "root", "curl", '
                '"https://api.openai.com/v1/items"])\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/subprocess_argv_sudo_dynamic_user_curl.py",
            (
                'subprocess.run(["sudo", "-u", user, "curl", '
                '"https://api.openai.com/v1/items"])\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/subprocess_env_split_curl.py",
            'subprocess.run(["env", "-S", "curl https://api.openai.com/v1/items"])\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/env_split_curl.sh",
            'env -S "curl -fsSL https://api.openai.com/v1/items"\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/spawn_argv_timeout_curl.ts",
            (
                'spawn("timeout", ["10", "curl", '
                '"https://api.openai.com/v1/items"]);\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/spawn_argv_timeout_dynamic_signal_curl.ts",
            (
                'spawn("timeout", ["-s", signal, "10", "curl", '
                '"https://api.openai.com/v1/items"]);\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/sudo_assignment_curl.sh",
            "sudo API_ENV=test curl https://api.openai.com/v1/items\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/nice_curl.sh",
            "nice -n 5 curl https://api.openai.com/v1/items\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/time_curl.sh",
            "time -f '%E' curl https://api.openai.com/v1/items\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/gtimeout_curl.sh",
            "gtimeout --foreground 10 curl https://api.openai.com/v1/items\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_long_options_network.sh",
            (
                "bash --noprofile --norc --rcfile /tmp/empty "
                '-c "curl -fsSL https://api.openai.com/v1/items"\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_eval_network.sh",
            'eval "curl -fsSL https://api.openai.com/v1/items"\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_eval_unquoted_network.sh",
            "eval curl -fsSL https://api.openai.com/v1/items\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_if_eval_unquoted_network.sh",
            "if eval curl -fsSL https://api.openai.com/v1/items; then :; fi\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_if_curl_network.sh",
            "if curl -fsSL https://api.openai.com/v1/items; then :; fi\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_function_curl_network.sh",
            "fetch_data() { curl -fsSL https://api.openai.com/v1/items; }\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_assignment_curl_network.sh",
            'API_URL=https://api.openai.com/v1/items curl "$API_URL"\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_assignment_env_split_network.sh",
            'API_URL=https://api.openai.com/v1/items env -S "curl $API_URL"\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_while_curl_network.sh",
            "while curl -fsSL https://api.openai.com/v1/items; do :; done\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_until_curl_network.sh",
            "until curl -fsSL https://api.openai.com/v1/items; do :; done\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_negated_curl_network.sh",
            "! curl -fsSL https://api.openai.com/v1/items\n",
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_case_curl_network.sh",
            (
                'case "$mode" in\n'
                "  live) curl -fsSL https://api.openai.com/v1/items ;;\n"
                "esac\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_case_eval_network.sh",
            (
                'case "$mode" in\n'
                "  live) eval curl -fsSL https://api.openai.com/v1/items ;;\n"
                "esac\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/shell_eval_multiple_args.sh",
            (
                'eval "set -e;" \\\n'
                '  "curl -fsSL https://api.openai.com/v1/items"\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/eval_fetch.ts",
            'eval(\'fetch("https://api.openai.com/v1/items")\');\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/xhr_open.ts",
            (
                "const xhr = new XMLHttpRequest();\n"
                'xhr.open("GET", "https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/xhr_open_dynamic_method.ts",
            (
                "const xhr = new XMLHttpRequest();\n"
                'xhr.open(method, "https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/xhr_open_arbitrary_handle.ts",
            (
                "const request = new XMLHttpRequest();\n"
                'request.open(method, "https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/xhr_open_new_receiver.ts",
            'new XMLHttpRequest().open("GET", "https://api.openai.com/v1/items");\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/xhr_open_grouped_handle.ts",
            (
                "const xhr = new XMLHttpRequest();\n"
                '(xhr).open("GET", "https://api.openai.com/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/python_exec_network_source.py",
            'exec("requests.get(\'https://api.openai.com/v1/items\')")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "cmuxTests/swift_request_trailing_closure.swift",
            (
                'request("https://api.openai.com/v1/items") { response in\n'
                "    handle(response)\n"
                "}\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/requests_request.py",
            'requests.request("GET", "https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/urllib3_method_first_request.py",
            'urllib3.PoolManager().request("GET", "https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/superagent_method_first.ts",
            'superagent("GET", "https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/superagent_dynamic_method.ts",
            'superagent(method, "https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/superagent_url_only.ts",
            'superagent("https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_module_stream.py",
            'httpx.stream("GET", "https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_client_get.py",
            'httpx.Client().get("https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_client_stream.py",
            (
                'httpx.Client().stream('
                '"GET", "https://api.openai.com/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_client_base_url_get.py",
            (
                'httpx.Client(base_url="https://api.openai.com")'
                '.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_parenthesized_client_base_url_get.py",
            (
                '(httpx.Client(base_url="https://api.openai.com"))'
                '.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_nested_client_get.py",
            (
                "httpx.Client("
                "timeout=httpx.Timeout(5), "
                'base_url="https://api.openai.com"'
                ').get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_multiline_client_get.py",
            (
                "httpx.Client(\n"
                "    timeout=httpx.Timeout(5),\n"
                '    base_url="https://api.openai.com",\n'
                ').get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_multiline_grouped_chain.ts",
            (
                "axios.create({\n"
                '  baseURL: "https://api.openai.com"\n'
                "})\n"
                '  .get("/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_stored_client_get.py",
            (
                'client = httpx.Client(base_url="https://api.openai.com")\n'
                'client.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_module_client_nested_shadow.py",
            (
                'client = httpx.Client(base_url="https://api.openai.com")\n'
                "def helper():\n"
                "    client = FakeClient()\n"
                'client.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_module_client_used_in_function.py",
            (
                'client = httpx.Client(base_url="https://api.openai.com")\n'
                "def test_items():\n"
                '    client.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_conditional_reassignment.ts",
            (
                'let client = axios.create({ baseURL: "https://api.openai.com" });\n'
                "if (useFake) {\n"
                "  client = makeFakeClient();\n"
                "}\n"
                'client.get("/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_parenthesized_stored_client_get.py",
            (
                'client = (httpx.Client(base_url="https://api.openai.com"))\n'
                'client.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_stored_client_explicit_public_target.py",
            (
                "client = httpx.Client()\n"
                'client.get("https://api.openai.com/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_context_client_get.py",
            (
                'with httpx.Client(base_url="https://api.openai.com") as client:\n'
                '    client.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_instance_client_get.py",
            (
                "class LiveClientTest:\n"
                "    def setUp(self):\n"
                '        self.client = httpx.Client(base_url="https://api.openai.com")\n'
                "\n"
                "    def test_items(self):\n"
                '        self.client.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_instance_client_source_order.py",
            (
                "class LiveClientTest:\n"
                "    def test_items(self):\n"
                '        self.client.get("/v1/items")\n'
                "\n"
                "    def setUp(self):\n"
                '        self.client = httpx.Client(base_url="https://api.openai.com")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/httpx_instance_client_teardown.py",
            (
                "class LiveClientTest:\n"
                "    def setUp(self):\n"
                '        self.client = httpx.Client(base_url="https://api.openai.com")\n'
                "\n"
                "    def tearDown(self):\n"
                "        self.client = None\n"
                "\n"
                "    def test_items(self):\n"
                '        self.client.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_client_get.ts",
            'axios.create().get("https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_options.ts",
            'axios.options("https://api.openai.com/v1/items")\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_request_base_url.ts",
            (
                'await axios.get("/v1/items", {\n'
                '  baseURL: "https://api.openai.com",\n'
                "});\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_nested_factory_options.ts",
            (
                "axios.create(makeConfig())"
                '.options("https://api.openai.com/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_client_base_url_get.ts",
            (
                'axios.create({ baseURL: "https://api.openai.com" })'
                '.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_parenthesized_client_base_url_get.ts",
            (
                '(axios.create({ baseURL: "https://api.openai.com" }))'
                '.get("/v1/items")\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_client_request_base_override.ts",
            (
                'axios.create({ baseURL: "http://127.0.0.1:4321" })'
                '.get("/v1/items", { baseURL: "https://api.openai.com" })\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_stored_client_get.ts",
            (
                'const client = axios.create({ baseURL: "https://api.openai.com" });\n'
                'await client.get("/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_exported_stored_client_get.ts",
            (
                'export const client = axios.create({ baseURL: "https://api.openai.com" });\n'
                'await client.get("/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_parenthesized_stored_client_get.ts",
            (
                'const client = (axios.create({ baseURL: "https://api.openai.com" }));\n'
                'await client.get("/v1/items");\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_stored_client_public_base_override.ts",
            (
                'const client = axios.create({ baseURL: "http://127.0.0.1:4321" });\n'
                'await client.get("/v1/items", '
                '{ baseURL: "https://api.openai.com" });\n'
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_instance_client_get.ts",
            (
                "class LiveClientTest {\n"
                "  beforeEach() {\n"
                '    this.client = axios.create({ baseURL: "https://api.openai.com" });\n'
                "  }\n"
                "\n"
                "  async testItems() {\n"
                '    await this.client.get("/v1/items");\n'
                "  }\n"
                "}\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/axios_class_field_client_get.ts",
            (
                "class LiveClientTest {\n"
                "  private readonly client: AxiosInstance = "
                'axios.create({ baseURL: "https://api.openai.com" });\n'
                "\n"
                "  async testItems() {\n"
                '    await this.client.get("/v1/items");\n'
                "  }\n"
                "}\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/requests_keyword_url.py",
            (
                "requests.get(\n"
                "    timeout=1,\n"
                '    url="https://api.openai.com/v1/items",\n'
                ")\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/requests_request_keyword_url.py",
            (
                "requests.request(\n"
                '    url="https://api.openai.com/v1/items",\n'
                '    method="GET",\n'
                ")\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/subprocess_shell_argv.py",
            'subprocess.run(["bash", "-c", "curl https://api.openai.com/v1/items"])\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/spawn_shell_argv.ts",
            'spawn("sh", ["-c", "curl https://api.openai.com/v1/items"])\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/python_command_source.py",
            (
                "subprocess.run([\n"
                '    "python3",\n'
                '    "-c",\n'
                '    "requests.get(\\\'https://api.openai.com/v1/items\\\')",\n'
                "])\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/node_eval_source.ts",
            (
                'spawn("node", [\n'
                '  "--eval",\n'
                '  "fetch(\\\'https://api.openai.com/v1/items\\\')",\n'
                "]);\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "web/tests/node_attached_eval_source.ts",
            (
                'spawn("node", [\n'
                '  "--eval=fetch(\\\'https://api.openai.com/v1/items\\\')",\n'
                "]);\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/multiline_subprocess_shell.py",
            (
                "subprocess.run(\n"
                '    "curl https://api.openai.com/v1/items",\n'
                "    shell=True,\n"
                ")\n"
            ),
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/env_curl.py",
            'subprocess.run(["/usr/bin/env", "curl", "https://api.openai.com/v1/items"])\n',
            {RULE_LIVE_NETWORK_HOST},
        ),
        (
            "tests/d.py",
            "sock.connect(('8.8.8.8', 53))\n",  # bare IP -> only the fixed port is high-confidence
            {RULE_FIXED_PORT_BIND},
        ),
        (
            "tests/port.py",
            "server.bind(('127.0.0.1', 8080))\n",
            {RULE_FIXED_PORT_BIND},
        ),
        (
            "webviews/test/port.test.ts",
            'labelExposure("machine-chip.connect-800ms", timeline("connecting", 800));\n',
            set(),
        ),
        (
            "tests/e.py",
            "time.sleep(0.3)\nassert widget.is_rendered()\n",
            {RULE_SLEEP_THEN_ASSERT},
        ),
        (
            "cmuxUITests/f.swift",
            "try await Task.sleep(nanoseconds: 300_000_000)\nXCTAssertTrue(view.exists)\n",
            {RULE_SLEEP_THEN_ASSERT},
        ),
        (
            "tests/sh.sh",
            "sleep 1\ntest -f /tmp/out || exit 1\n",
            set(),  # shell `test -f` is not in our assertion vocabulary; ensure no false negative is required
        ),
        # Shell bare-command sleep at statement start, then an assertion helper.
        (
            "tests/sh2.sh",
            "sleep 0.3\nassert \"$actual\" \"$expected\"\n",
            {RULE_SLEEP_THEN_ASSERT},
        ),
        # A condition poll bounded by a Task.yield() count, not a deadline
        # (#13903). The observed failure: SimulatorPanelThemeTests, 100 yields.
        (
            "cmuxTests/yield_poll.swift",
            (
                "        for _ in 0..<100 {\n"
                "            if panel.coordinator.frameTransport != nil { break }\n"
                "            await Task.yield()\n"
                "        }\n"
                "        #expect(panel.coordinator.frameTransport != nil)\n"
            ),
            {RULE_YIELD_COUNT_POLL},
        ),
        (
            "Packages/macOS/Kit/Tests/KitTests/yield_poll_return.swift",
            (
                "    for _ in 0 ..< 1_000 {\n"
                "        if await gate.pendingCount >= count { return }\n"
                "        await Task.yield()\n"
                "    }\n"
            ),
            {RULE_YIELD_COUNT_POLL},
        ),
        (
            "cmuxTests/yield_poll_guard.swift",
            (
                "    for _ in 1...256 {\n"
                "        await Task.yield()\n"
                "        guard session.state != .connected else { return }\n"
                "    }\n"
            ),
            {RULE_YIELD_COUNT_POLL},
        ),
        (
            "cmuxTests/yield_poll_one_line.swift",
            "for _ in 0..<20 { if model.isReady { break }; await Task.yield() }\n",
            {RULE_YIELD_COUNT_POLL},
        ),
        # A yield bound passed in as a parameter is still a count, not a
        # deadline. CmuxSidebarGit's shared reader helpers hid 5_000-yield
        # polls behind `maxYields` and failed in 0.09 s on a loaded runner.
        (
            "Packages/macOS/Kit/Tests/KitTests/yield_poll_param.swift",
            (
                "    func waitForProbe(maxYields: Int = 5_000) async -> Bool {\n"
                "        for _ in 0..<maxYields {\n"
                "            if probed.count >= 1 { return true }\n"
                "            await Task.yield()\n"
                "        }\n"
                "        return false\n"
                "    }\n"
            ),
            {RULE_YIELD_COUNT_POLL},
        ),
        # A wall-clock window decides what a frame test counts (streaming-parked-still: an offset change
        # was the reader's while it came within INPUT_MS of a wheel event; a starved runner broke it).
        (
            "webviews/test/wall_clock_window.test.ts",
            "        const recent = now.t - now.input <= INPUT_MS;\n",
            {RULE_WALL_CLOCK_WINDOW},
        ),
        (
            "webviews/test/wall_clock_watch.test.ts",
            "    while (Date.now() - start < LEAVE_MS) later = await look(page, x, y);\n",
            {RULE_WALL_CLOCK_WINDOW},
        ),
    ]

    negatives: list[tuple[str, str]] = [
        # Git writes through the helper; git reads only; a git hook helper (not a test).
        (
            "tests/git_write_helper.py",
            "import git_fixture_env\nsubprocess.run(['git', '-C', repo, 'commit', '-qm', 'x'], check=True)\n",
        ),
        (
            "scripts/ci/tests/git_write_helper.test.sh",
            'source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"\nw=$(mktemp -d)\ngit_fixture_init "$w"\n'
            'git -C "$w" commit -q --allow-empty -m x\n',
        ),
        (
            "tests/git_read_only_event_names.py",
            "import subprocess\ntext = subprocess.run(['git', '-C', root, 'show', 'origin/main:x.py'],\n"
            "                      capture_output=True).stdout\n\n\n\n\ndef run(event='push'):\n    return event\n",
        ),
        (
            "tests/git_read_only_plain.py",
            "import subprocess\nsubprocess.run(['git', 'rev-parse', 'HEAD'], check=True)\n",
        ),
        # Real loads: the by-path loader every Python test uses, a loader function, a runpy load, and a shell
        # `source` or `.` after a separator or inside an if.
        (
            "tests/git_write_by_path_loader.py",
            "import importlib.util as _git_fixture_importlib  # noqa: E402\n"
            "from os import path as _git_fixture_path  # noqa: E402\n"
            "_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(\n"
            "    \"git_fixture_env\", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)),"
            " \"git_fixture_env.py\"))\n"
            "git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)\n"
            "_git_fixture_spec.loader.exec_module(git_fixture_env)\n"
            "subprocess.run(['git', '-C', repo, 'commit', '-qm', 'x'], check=True)\n",
        ),
        (
            "tests/git_write_loader_function.py",
            "import importlib.util\nfrom pathlib import Path\nHELPER = Path(__file__).parent / 'git_fixture_env.py'\n"
            "def _load():\n    spec = importlib.util.spec_from_file_location('fixture', HELPER)\n"
            "    module = importlib.util.module_from_spec(spec)\n    spec.loader.exec_module(module)\n"
            "    return module\nfixture = _load()\nsubprocess.run(['git', 'init', d], check=True)\n",
        ),
        (
            "tests/git_write_runpy.py",
            "import runpy, tempfile\nrunpy.run_path('tests/git_fixture_env.py')\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', '-C', d, 'init'])\n",
        ),
        (
            "scripts/ci/tests/git_write_sourced_after_separator.test.sh",
            'set -e; . "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"\nw=$(mktemp -d)\ngit_fixture_init "$w"\n'
            'git -C "$w" commit -q --allow-empty -m x\n',
        ),
        (
            "scripts/ci/tests/git_write_sourced_in_if.test.sh",
            'if [[ -n "$ROOT" ]]; then\n  source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"\nfi\n'
            'w=$(mktemp -d)\ngit_fixture_init "$w"\ngit -C "$w" commit -q --allow-empty -m x\n',
        ),
        # Text naming the helper does not start git-fixture-exit-trap either: no source, no helper trap to replace.
        (
            "scripts/ci/tests/exit_trap_echo_names_helper.test.sh",
            'echo "run: source lib/git-fixture.sh first"\ntmp=$(mktemp -d)\ntrap \'rm -rf "$tmp"\' EXIT\n',
        ),
        # Resolved actions that clean up first: an inline assignment, a variable, a function name, a double-quoted
        # text, and a forwarded positional parameter (the helper's own `trap` wrapper).
        (
            "scripts/cmux-next/tests/reraise_resolved_ok.test.sh",
            "set -e\ntmp=$(mktemp -d)\na='s=$?; rm -rf \"$tmp\"; exit \"$s\"'; trap \"$a\" EXIT\n"
            "git_fixture_trap_exit \"$a\"\ncleanup() { rm -rf \"$tmp\"; }\ngit_fixture_trap_exit cleanup\n"
            "trap \"rm -rf '$tmp'\" EXIT\nforward() {\n  local action=$1\n  git_fixture_trap_exit \"$action\"\n}\n",
        ),
        # Exit cleanup through the helper; an EXIT trap set before sourcing; INT alone; `trap -p EXIT`.
        # Cleanup first, then re-raise; a status call only after set +e; no re-raise at all.
        (
            "scripts/cmux-next/tests/reraise_ok.test.sh",
            "set -euo pipefail\ntmp=$(mktemp -d)\ntrap 's=$?; rm -rf \"$tmp\"; exit \"$s\"' EXIT\n"
            "_t='_s=$?; set +e; _remove_dir; _keep_return \"$_s\"; eval \"$caller\"; exit \"$_s\"'\n"
            "builtin trap -- \"$_t\" EXIT\ncleanup() { [[ -n \"$pid\" ]] && kill \"$pid\"; rm -rf \"$tmp\"; }\n"
            "trap cleanup EXIT\n",
        ),
        (
            "scripts/cmux-next/tests/trap_ok.test.sh",
            'trap \'echo early\' EXIT\nsource "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"\n'
            'tmp=$(mktemp -d)\ngit_fixture_trap_exit \'rm -rf "$tmp"\'\ntrap \'exit 130\' INT\nprev=$(trap -p EXIT)\n'
            'trap "echo EXIT" TERM\n',
        ),
        # A clock the test advances by hand.
        (
            "webviews/test/fake_clock_window.test.ts",
            "      if (time.now() - lostAt >= RECONNECT_LINE_AFTER_MS) recoveredAt = time.now();\n",
        ),
        # A configured constant, no subtraction of stamps.
        (
            "webviews/test/configured_window.test.ts",
            "      expect(config.retryDelay <= RETRY_DELAY_MS).toBe(true);\n",
        ),
        # A temp git repo whose test imports the auto-maintenance opt-out.
        (
            "tests/git_fixture_ok.py",
            "import tempfile\nimport git_fixture_env  # noqa: F401\n"
            "d = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n",
        ),
        # Only reads git (no repository is written) beside an unrelated temp dir.
        (
            "tests/git_read_only.py",
            "import tempfile\nout = tempfile.mkdtemp()\nsubprocess.run(['git', 'rev-parse', 'HEAD'])\n",
        ),
        # A shell test that sources the shared fixture.
        (
            "scripts/cmux-next/tests/ok.test.sh",
            'source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"\nd=$(mktemp -d)\ngit -C "$d" init -q\n',
        ),
        # A child env that inherits os.environ (which carries the opt-out).
        (
            "tests/git_env_inherits.py",
            "import tempfile\nimport git_fixture_env\nd = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n"
            "env = {**os.environ, 'PATH': '/usr/bin:/bin', 'HOME': d}\n",
        ),
        # A scratch env passed through the helper, before or after it is built.
        (
            "tests/git_env_helper.py",
            "import tempfile\nimport git_fixture_env\nd = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n"
            "self.env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}\n"
            "git_fixture_env.without_auto_maintenance(self.env)\n"
            "other = git_fixture_env.fixture_env({'PATH': '/usr/bin', 'HOME': d})\n",
        ),
        # A few extra variables (no PATH or HOME) are not a whole environment; one in a string is test data.
        (
            "tests/git_env_extras.py",
            "import tempfile\nimport git_fixture_env\nd = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n"
            "run(env={'GH_TOKEN': 'x'})\nSOURCE = \"subprocess.run(['x'], env={'PATH': HERE})\"\n",
        ),
        # A private folder from mktemp, even one made under ${TMPDIR:-/tmp}.
        (
            "scripts/cmux-next/tests/lib/private.sh",
            'dir=$(mktemp -d "${TMPDIR:-/tmp}/cmux-git-fixture.XXXXXXXX")\nprintf x >"$dir/global.gitconfig"\n',
        ),
        # "/tmp/" inside a longer path, and a /tmp path that is only test data in an assertion.
        (
            "tests/tmp_data_only.sh",
            'rm -rf "$TMP/build/tmp/stamp"\nmkdir -p "$TMP/cache/tmp/job"\n[[ "$out" == /tmp/x ]] || fail\n',
        ),
        (
            "tests/tmp_assert_only.py",
            "import tempfile\nd = tempfile.mkdtemp()\nself.assertIn('/tmp/cmux-x.sock', out)\n# open('/tmp/x')\n",
        ),
        # Outside the tests and hook helpers this rule covers.
        (
            "scripts/tool.sh",
            'log=/tmp/tool.log\n',
        ),
        # Bare remotes through the helper.
        (
            "tests/git_bare_helper.py",
            "import tempfile\nimport git_fixture_env\nd = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n"
            "git_fixture_env.init_repo(remote, '--bare', '-b', 'main')\n"
            "git_fixture_env.clone_repo(work, origin, '--bare')\n",
        ),
        # A test that names a bare repository in prose or reads one (no --bare/--mirror create).
        (
            "tests/git_bare_mentions.py",
            "import tempfile\nimport git_fixture_env\nd = tempfile.mkdtemp()\nsubprocess.run(['git', '-C', d, 'init'])\n"
            "REASON = 'fetches into a scratch `git init` cache'\nsubprocess.run(['git', 'rev-parse', '--is-bare-repository'])\n",
        ),
        (
            "scripts/cmux-next/tests/bare-ok.test.sh",
            'source "$ROOT/scripts/cmux-next/tests/lib/git-fixture.sh"\nd=$(mktemp -d)\n'
            'git_fixture_init --bare -b feat "$d/r.git"\ngit_fixture_clone --bare "$d/r.git" "$d/c.git"\n',
        ),
        # The shell-tree reads keep what was right: a loader wrapper the file defines, git's own maintenance opt-out
        # (scripts/ci is outside git-write-without-fixture's folders), an action that cleans up before a later
        # assignment, and a function named in quotes that cleans up first.
        (
            "tests/git_write_own_loader_wrapper.py",
            "import importlib.util, subprocess\ndef _load(name, path):\n"
            "    spec = importlib.util.spec_from_file_location(name, path)\n    return spec\n"
            "fixture = _load('git_fixture_env', HERE / 'git_fixture_env.py')\n"
            "subprocess.run(['git', 'init', d], check=True)\n",
        ),
        (
            "scripts/ci/temp_repo_opt_out_argv.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', '-c', 'maintenance.auto=false', '-C', d, 'init'])\n",
        ),
        # A string a shell runs is code: bash -c's script, or a command line with shell=True.
        (
            "scripts/ci/temp_repo_opt_out_bash_c.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['bash', '-c', 'git -c maintenance.auto=false init -q \"$0\"', d])\n",
        ),
        (
            "scripts/ci/temp_repo_opt_out_shell_true.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "subprocess.run(f'git -c maintenance.auto=false init -q {d}', shell=True)\n",
        ),
        # The spread is resolved in the file as written: a '#' inside a string does not cut the module short.
        (
            "scripts/ci/env_spread_after_hash_string.py",
            "import os, subprocess, tempfile\nscript = '#!/bin/sh'\nd = tempfile.mkdtemp()\n"
            "env = {**os.environ, 'GIT_CONFIG_NOSYSTEM': '1'}\n"
            "subprocess.run(['git', '-c', 'maintenance.auto=false', 'init', d], env={**env, 'PATH': '/bin'})\n",
        ),
        # A spread that resolves to os.environ, directly or through an attribute set elsewhere, inherits it.
        (
            "scripts/ci/env_spread_from_environ.py",
            "import os, subprocess, tempfile\nclass H:\n    def __init__(self):\n"
            "        self.env = {**os.environ, 'PATH': '/bin'}\nh = H()\nbase = dict(os.environ)\n"
            "d = tempfile.mkdtemp()\nenv = {'PATH': '/bin', **h.env}\nenv2 = {'HOME': d, **base}\n"
            "subprocess.run(['git', '-c', 'maintenance.auto=false', 'init', d], env=env)\n",
        ),
        # What does run still counts: a called function's source and assignments, builtin source, an exported
        # GIT_CONFIG pair, an env passed to git, a module's own git wrapper.
        (
            "scripts/ci/tests/source_in_called_function.test.sh",
            "setup() {\n  source scripts/cmux-next/tests/lib/git-fixture.sh\n}\nsetup\nd=$(mktemp -d)\n"
            "git -C \"$d\" init -q\n",
        ),
        (
            "scripts/ci/tests/source_through_builtin.test.sh",
            "builtin source scripts/cmux-next/tests/lib/git-fixture.sh\nd=$(mktemp -d)\ngit -C \"$d\" init -q\n",
        ),
        (
            "scripts/ci/temp_repo_export_config_pair.sh",
            "export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false\nd=$(mktemp -d)\n"
            "git -C \"$d\" init -q\n",
        ),
        (
            "scripts/ci/temp_repo_env_config_pair.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "env = {'GIT_CONFIG_COUNT': '1', 'GIT_CONFIG_KEY_0': 'maintenance.auto', 'GIT_CONFIG_VALUE_0': 'false'}\n"
            "subprocess.run(['git', 'init', d], env=env)\n",
        ),
        (
            "scripts/ci/temp_repo_opt_out_wrapper.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\ndef run_it(*args):\n"
            "    return subprocess.run(['git', *args], check=True)\nrun_it('-c', 'maintenance.auto=false', 'init', d)\n",
        ),
        (
            "scripts/cmux-next/tests/reraise_called_function_ok.test.sh",
            "tmp=$(mktemp -d)\na='s=$?; (exit \"$s\"); rm -rf \"$tmp\"'\nfix() {\n  a='rm -rf \"$tmp\"'\n}\nfix\n"
            "trap \"$a\" EXIT\n",
        ),
        # What runs still counts, at the point it runs (#41891 F1-F3, hq#9863 F1-F5).
        (
            "scripts/ci/tests/source_in_called_function_keyword.test.sh",
            "function setup {\n  source scripts/cmux-next/tests/lib/git-fixture.sh\n}\nsetup\nd=$(mktemp -d)\n"
            "git -C \"$d\" init -q\n",
        ),
        (
            "scripts/ci/tests/source_in_called_function_keyword_line.test.sh",
            "function setup { source scripts/cmux-next/tests/lib/git-fixture.sh; }\nsetup\nd=$(mktemp -d)\n"
            "git -C \"$d\" init -q\n",
        ),
        (
            "scripts/ci/tests/source_in_called_function_timed.test.sh",
            "setup() {\n  source scripts/cmux-next/tests/lib/git-fixture.sh\n}\ntime setup\nd=$(mktemp -d)\n"
            "git -C \"$d\" init -q\n",
        ),
        # hq#9863 F2: each call runs the definition active when it runs, not the file's last one.
        (
            "scripts/ci/tests/source_in_function_redefined_later.test.sh",
            "setup() {\n  source scripts/cmux-next/tests/lib/git-fixture.sh\n}\nsetup\nsetup() {\n  :\n}\n"
            "d=$(mktemp -d)\ngit -C \"$d\" init -q\n",
        ),
        (
            "tests/test_fixture_loaded_in_setup.py",
            "import importlib.util, subprocess, tempfile\ndef load():\n"
            "    return importlib.util.spec_from_file_location('git_fixture_env', 'tests/git_fixture_env.py')\n"
            "class T:\n    def setUp(self):\n        load()\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', '-c', 'maintenance.auto=false', 'init', d])\n",
        ),
        # #41891 F3: an exported pair, by declare -x or by export after the assignment, reaches git.
        (
            "scripts/ci/temp_repo_declare_x_config_pair.sh",
            "declare -x GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false\nd=$(mktemp -d)\n"
            "git -C \"$d\" init -q\n",
        ),
        (
            "scripts/ci/temp_repo_assign_then_export_config_pair.sh",
            "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false\n"
            "export GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0\nd=$(mktemp -d)\ngit -C \"$d\" init -q\n",
        ),
        # hq#9863 F4: a module-level `args` is not the function's own *args.
        (
            "scripts/ci/temp_repo_opt_out_wrapper_shadowed_args.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\nargs = ['git', 'init', d]\ndef run_it(*args):\n"
            "    return subprocess.run(['git', *args], check=True)\nrun_it('-c', 'maintenance.auto=false', 'init', d)\n",
        ),
        # hq#9863 F5: the argv or command line given as args=.
        (
            "scripts/ci/temp_repo_opt_out_args_keyword.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "subprocess.run(args=['git', '-c', 'maintenance.auto=false', 'init', d])\n",
        ),
        (
            "scripts/ci/temp_repo_opt_out_args_keyword_shell_true.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "subprocess.run(args=f'git -c maintenance.auto=false init -q {d}', shell=True)\n",
        ),
        (
            "scripts/ci/temp_repo_opt_out_args_keyword_bash_c.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\n"
            "subprocess.run(args=['bash', '-c', 'git -c maintenance.auto=false init -q \"$0\"', d])\n",
        ),
        # Review of hq#9900 (the same reader): F1, NAME=value words before a function call are in the environment of
        # every command in its body.
        (
            "scripts/ci/temp_repo_prefix_env_function_call.sh",
            "f() {\n  git -C \"$d\" init -q\n}\nd=$(mktemp -d)\n"
            "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false f\n",
        ),
        # F2: `global NAME` in a nested function is the module's NAME, not the enclosing function's.
        (
            "scripts/ci/temp_repo_global_args_in_nested_function.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\nargs = ['-c', 'maintenance.auto=false', 'init', d]\n"
            "def outer(*args):\n    def inner():\n        global args\n        subprocess.run(['git', *args])\n"
            "    inner()\nouter()\n",
        ),
        # F3: unittest calls a module's load_tests hook.
        (
            "tests/test_load_tests_hook_loads_fixture.py",
            "import importlib.util, subprocess, tempfile\ndef load_tests(loader, tests, pattern):\n"
            "    importlib.util.spec_from_file_location('git_fixture_env', 'tests/git_fixture_env.py')\n"
            "    return tests\nd = tempfile.mkdtemp()\n"
            "subprocess.run(['git', '-c', 'maintenance.auto=false', 'init', d])\n",
        ),
        (
            "scripts/ci/temp_repo_opt_out_config.py",
            "import subprocess, tempfile\nd = tempfile.mkdtemp()\ngit('config', 'maintenance.auto', 'false')\n"
            "subprocess.run(['git', '-C', d, 'commit', '-qm', 'x'])\n",
        ),
        (
            "scripts/ci/temp_repo_opt_out.sh",
            "d=$(mktemp -d)\ngit -C \"$d\" init -q\ngit -C \"$d\" config maintenance.auto false\n"
            "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false git -C \"$d\" commit -qm x\n",
        ),
        (
            "scripts/cmux-next/tests/reraise_order_ok.test.sh",
            "set -e\ntmp=$(mktemp -d)\na='s=$?; rm -rf \"$tmp\"; exit \"$s\"'; trap \"$a\" EXIT; a='(exit 1); rm -rf x'\n"
            "cleanup() { rm -rf \"$tmp\"; }\ntrap 'cleanup' EXIT\nb=cleanup; trap \"$b\" EXIT\n",
        ),
        # A function's `return` leaves only the function: it restores $? (here with errexit off) and the trap goes
        # on to its cleanup and exit (the helper's own exit trap).
        (
            "scripts/cmux-next/tests/reraise_function_return_ok.test.sh",
            "tmp=$(mktemp -d)\nret() { return \"$1\"; }\nact='s=$?; set +e; rm -rf \"$tmp\"; ret \"$s\"; eval \"${c:-:}\"; exit \"$s\"'\n"
            "arm() {\n  builtin trap -- \"$act\" EXIT\n}\narm\n",
        ),
        # The helper is the opt-out: git_fixture_init writes it into the repo it inits.
        (
            "scripts/cmux-next/tests/lib/git-fixture.sh",
            "opt=(maintenance.auto=false)\ngit_fixture_init() {\n  git init -q \"$1\" || return\n"
            "  for pair in \"${opt[@]}\"; do git -C \"$1\" config \"${pair%%=*}\" \"${pair#*=}\"; done\n}\n"
            "d=$(mktemp -d); git_fixture_init \"$d\"\n",
        ),
        # Deterministic scenario-pacing sleep with NO following assertion.
        (
            "tests/n1.py",
            "time.sleep(0.05)\nproc.write('next command\\n')\nproc.flush()\n",
        ),
        # Deadline-bounded poll of a real predicate: sleep is inside a while loop.
        (
            "tests/n2.py",
            (
                "deadline = time.monotonic() + 5\n"
                "while time.monotonic() < deadline:\n"
                "    if widget.is_rendered():\n"
                "        break\n"
                "    time.sleep(0.05)\n"
                "assert widget.is_rendered()\n"
            ),
        ),
        # data: URL must not be a live-network finding.
        (
            "web/tests/n3.ts",
            "const img = 'data:image/png;base64,iVBORw0KGgoAAAA'\n",
        ),
        # loopback URL is allowed.
        (
            "web/tests/n4.ts",
            "await fetch('http://127.0.0.1:4321/health')\n",
        ),
        # localhost URL is allowed.
        (
            "web/tests/n5.ts",
            "await fetch('http://localhost/health')\n",
        ),
        # Ephemeral port 0 bind is allowed.
        (
            "tests/n6.py",
            "server.bind(('127.0.0.1', 0))\n",
        ),
        # Virtual-clock advance + invariant assert: not a wall-clock assert.
        (
            "cmuxTests/n7.swift",
            "clock.advance(by: .milliseconds(250))\nXCTAssertEqual(model.state, .timedOut)\n",
        ),
        # Awaiting a real expectation/signal then asserting an invariant.
        (
            "cmuxTests/n8.swift",
            "await fulfillment(of: [didFinish], timeout: 5)\nXCTAssertEqual(result, .ok)\n",
        ),
        # Asserting a count (non-duration) against a literal is fine.
        (
            "tests/n9.py",
            "assert len(rows) < 100\n",
        ),
        # example.com placeholder is RFC-reserved, not live network.
        (
            "web/tests/n10.ts",
            "const base = 'https://example.com'\n",
        ),
        # A sleep then a loop header (poll) afterward, not gated by the sleep.
        (
            "tests/n11.py",
            "time.sleep(0.1)\nwhile not done():\n    poll()\n",
        ),
        # Version-looking dotted number, not a network target.
        (
            "tests/n12.py",
            "assert version == '1.2.3'\n",
        ),
        # Bare public IP in a data fixture (route table) is too ambiguous to flag.
        (
            "web/tests/n13.ts",
            'const r = { endpoint: { host: "8.8.8.8", port: 53 } }\n',
        ),
        # CGNAT (Tailscale) host inside a real URL is private, not live network.
        (
            "web/tests/n14.ts",
            "await fetch('http://100.64.1.2:51001/status')\n",
        ),
        # Arrow function and a count assertion sharing a *_ms property name.
        (
            "web/tests/n15.ts",
            'expect(attrs.filter((a) => a.key === "vm.total_ms")).toHaveLength(1)\n',
        ),
        # XCTAssertEqual on a non-duration value with a literal: not a latency assert.
        (
            "cmuxTests/n16.swift",
            "XCTAssertEqual(rows.count, 3)\n",
        ),
        # Public URL used as a STRING fixture (no network verb): not live network.
        (
            "web/tests/n17.ts",
            'expect(text).toContain("Docs: https://cmux.com/docs/api")\n',
        ),
        (
            "web/tests/n18.ts",
            'const llms = buildLlmsText("https://cmux.com")\n',
        ),
        # A rendered shell command is output text. Merely asserting that it is
        # present does not execute curl or open a network connection.
        (
            "web/tests/n18b.ts",
            'expect(html).toContain("curl -fsSL https://cmux.com/install.sh | sh")\n',
        ),
        # The same applies to source-code examples embedded in asserted text.
        (
            "web/tests/n18c.ts",
            'expect(help).toContain("fetch(\\"https://cmux.com/status\\")")\n',
        ),
        # A process-launch example remains inert when the launcher itself is
        # part of the asserted string rather than executable code.
        (
            "web/tests/n18d.ts",
            "expect(help).toContain('execSync(\\\"curl https://cmux.com/status\\\")')\n",
        ),
        # Unrelated object methods named exec/eval/spawn do not launch processes.
        (
            "web/tests/n18d_regex_exec.ts",
            'pattern.exec("curl https://api.openai.com/v1/items")\n',
        ),
        (
            "web/tests/n18d_schema_eval.ts",
            'schema.eval("fetch(\\\"https://api.openai.com/v1/items\\\")")\n',
        ),
        (
            "web/tests/n18d_pool_spawn.ts",
            (
                'pool.spawn("curl", [\n'
                '  "https://api.openai.com/v1/items",\n'
                "]);\n"
            ),
        ),
        (
            "web/tests/n18d_request_helper.ts",
            (
                'function request(body, url = "https://cmux.com/status") {\n'
                "  return new Request(url, { body });\n"
                "}\n"
            ),
        ),
        (
            "web/tests/n18d_fake_open.ts",
            'fake.open("read", "https://api.openai.com/v1/items");\n',
        ),
        (
            "tests/n18d_python_exec.py",
            'exec("print(\'curl https://api.openai.com/v1/items\')")\n',
        ),
        # Plain template text is still fixture data; only `${...}` regions are
        # executable JavaScript.
        (
            "web/tests/n18e.ts",
            'const example = `fetch("https://api.openai.com/v1/items")`;\n',
        ),
        # Escaped braces are literal f-string text, not a replacement field.
        (
            "tests/n18f.py",
            'payload = f"{{requests.get(\'https://api.openai.com/v1/items\')}}"\n',
        ),
        # An escaped Swift interpolation marker is inert string text.
        (
            "cmuxTests/n18f_swift_escaped_interpolation.swift",
            (
                'let example = "\\\\(fetch('
                '\\"https://api.openai.com/v1/items\\"))"\n'
            ),
        ),
        # A rendered shell invocation remains inert when the shell launcher is
        # itself inside asserted fixture text.
        (
            "web/tests/n18g.ts",
            'expect(help).toContain(\'bash -c "curl https://api.openai.com/v1/items"\')\n',
        ),
        # A network-looking later argv element is data passed to a different
        # executable, not a command of its own.
        (
            "tests/n18h.py",
            'subprocess.run(["printf", "curl https://api.openai.com/v1/items"])\n',
        ),
        (
            "web/tests/n18i.ts",
            'spawn("echo", ["curl https://api.openai.com/v1/items"])\n',
        ),
        (
            "tests/n18i_subprocess_sudo_option_value.py",
            (
                'subprocess.run(["sudo", "-p", "curl", "echo", '
                '"https://api.openai.com/v1/items"])\n'
            ),
        ),
        (
            "tests/n18i_subprocess_sudo_dynamic_argument.py",
            (
                'subprocess.run(["sudo", sudo_argument, "curl", '
                '"https://api.openai.com/v1/items"])\n'
            ),
        ),
        (
            "web/tests/n18i_spawn_timeout_option_value.ts",
            (
                'spawn("timeout", ["-s", "curl", "10", "echo", '
                '"https://api.openai.com/v1/items"]);\n'
            ),
        ),
        # An empty Node shell path is falsey and leaves the command in direct
        # executable mode; the whitespace-containing command cannot run curl.
        (
            "web/tests/n18i_empty_shell.ts",
            (
                'child_process.spawn("curl https://api.openai.com/v1/items", {\n'
                '  shell: "",\n'
                "});\n"
            ),
        ),
        # A dictionary entry named shell is process environment data, not
        # Python's shell= call argument.
        (
            "tests/n18i_python_shell_env.py",
            (
                'subprocess.run("curl https://api.openai.com/v1/items",\n'
                '    env={"shell": "/bin/bash"})\n'
            ),
        ),
        # Bun's object form executes only cmd[0]. Later argv strings and option
        # metadata are data and must not become network invocation targets.
        (
            "web/tests/n18i_bun_options_data.ts",
            (
                "Bun.spawn({\n"
                '  cmd: ["printf", "curl https://api.openai.com/v1/items"],\n'
                '  env: { DOCS_URL: "https://cmux.com" },\n'
                "});\n"
            ),
        ),
        # Unquoted shell arguments are still data when curl does not own
        # command position.
        (
            "tests/n18i_shell_argument.sh",
            "printf curl https://api.openai.com/v1/items\n",
        ),
        (
            "tests/n18i_timeout_inert_curl.sh",
            (
                "timeout 10 printf '%s\\n' "
                "'curl https://api.openai.com/v1/items'\n"
            ),
        ),
        (
            "tests/n18i_sudo_inert_curl.sh",
            "sudo echo curl https://api.openai.com/v1/items\n",
        ),
        (
            "tests/n18i_timeout_option_value.sh",
            "timeout -s curl 10 echo https://api.openai.com/v1/items\n",
        ),
        (
            "tests/n18i_sudo_option_value.sh",
            "sudo -p curl echo https://api.openai.com/v1/items\n",
        ),
        (
            "tests/n18i_time_option_value.sh",
            "time -f curl echo https://api.openai.com/v1/items\n",
        ),
        # Redirections do not promote later argv data into command position.
        (
            "tests/n18i_shell_redirected_argument.sh",
            "printf >\"$TMP/out\" curl https://api.openai.com/v1/items\n",
        ),
        # Merely passing eval and curl as arguments does not execute either one.
        (
            "tests/n18i_shell_eval_argument.sh",
            "printf eval curl https://api.openai.com/v1/items\n",
        ),
        # Eval parses its joined arguments as a shell command. Curl is inert
        # when it is only an argument to the command selected by that source.
        (
            "tests/n18i_shell_eval_data_argument.sh",
            "eval echo curl https://api.openai.com/v1/items\n",
        ),
        # A case pattern names data, not a command. The command begins only
        # after the arm's unmatched close parenthesis.
        (
            "tests/n18i_shell_case_pattern.sh",
            (
                'case "$mode" in\n'
                '  curl) printf "%s\\n" "https://api.openai.com/v1/items" ;;\n'
                "esac\n"
            ),
        ),
        # Python does not split a string command unless shell=True is explicit.
        (
            "tests/n18j.py",
            'subprocess.run("curl https://api.openai.com/v1/items")\n',
        ),
        # Shell-looking later arguments remain inert when the actual executable
        # is not a shell.
        (
            "tests/n18k.py",
            'subprocess.run(["printf", "bash", "-c", "curl https://api.openai.com/v1/items"])\n',
        ),
        # A later quoted argv element is not the executable when argv[0] is a
        # dynamic expression.
        (
            "tests/n18k_dynamic_command.py",
            (
                "subprocess.run([\n"
                "    helper,\n"
                '    "curl",\n'
                '    "https://api.openai.com/v1/items",\n'
                "])\n"
            ),
        ),
        # Multiline literal contents are fixture text in every scanned language,
        # even when a middle physical line looks like executable source.
        (
            "tests/n18l.py",
            (
                'fixture = """\n'
                'fetch("https://api.openai.com/v1/items")\n'
                '"""\n'
            ),
        ),
        (
            "web/tests/n18m.ts",
            (
                "const fixture = `\n"
                'fetch("https://api.openai.com/v1/items")\n'
                "`;\n"
            ),
        ),
        (
            "cmuxTests/n18n.swift",
            (
                'let fixture = """\n'
                'fetch("https://api.openai.com/v1/items")\n'
                '"""\n'
            ),
        ),
        # Hash comments are inert in Python and at shell word boundaries.
        (
            "tests/n18o_python_line_comment.py",
            '# fetch("https://api.openai.com/v1/items")\n',
        ),
        (
            "tests/n18o_shell_whitespace_comment.sh",
            "printf ok; # curl -fsSL https://api.openai.com/v1/items\n",
        ),
        (
            "tests/n18o_shell_operator_comment.sh",
            "printf ok;# curl -fsSL https://api.openai.com/v1/items\n",
        ),
        # Network examples inside C-style block comments remain inert.
        (
            "web/tests/n18o.ts",
            (
                "/*\n"
                'fetch("https://api.openai.com/v1/items");\n'
                "*/\n"
            ),
        ),
        # Swift block comments nest, so the outer comment still owns source
        # after the inner close delimiter.
        (
            "cmuxTests/n18p.swift",
            (
                "/* outer\n"
                "/* inner */\n"
                'fetch("https://api.openai.com/v1/items")\n'
                "*/\n"
            ),
        ),
        # A later shell statement is not source consumed by the preceding eval.
        (
            "tests/n18q_eval_statement.sh",
            (
                'eval "printf ok"; '
                'printf "%s\\n" "curl https://api.openai.com/v1/items"\n'
            ),
        ),
        # Public metadata does not turn a loopback argv target into live access.
        (
            "tests/n18r_argv_env_url.py",
            (
                "subprocess.run(\n"
                '    ["curl", "http://127.0.0.1:4321/health"],\n'
                '    env={"DOCS_URL": "https://cmux.com"},\n'
                ")\n"
            ),
        ),
        # Network API metadata is not the target URL.
        (
            "web/tests/n18s_fetch_header.ts",
            (
                "await fetch(\n"
                '  "http://127.0.0.1:4321/health",\n'
                '  { headers: { Referer: "https://cmux.com" } },\n'
                ");\n"
            ),
        ),
        (
            "tests/n18t_requests_header.py",
            (
                "requests.get(\n"
                '    "http://127.0.0.1:4321/health",\n'
                '    headers={"Referer": "https://cmux.com"},\n'
                ")\n"
            ),
        ),
        # A labeled loopback target stays local even when later metadata is public.
        (
            "tests/n18u_requests_keyword_url.py",
            (
                "requests.get(\n"
                "    timeout=1,\n"
                '    url="http://127.0.0.1:4321/health",\n'
                '    headers={"Referer": "https://cmux.com"},\n'
                ")\n"
            ),
        ),
        # Interpreter script arguments are data, not evaluated command source.
        (
            "tests/n18v_python_script_argument.py",
            (
                "subprocess.run([\n"
                '    "python3",\n'
                '    "script.py",\n'
                '    "requests.get(\\\'https://api.openai.com/v1/items\\\')",\n'
                "])\n"
            ),
        ),
        # Interpreted source must still be parsed for command position: printing
        # a network-looking example is not a live request.
        (
            "tests/n18v_bash_echo_source.py",
            (
                "subprocess.run([\n"
                '    "bash", "-c", "echo curl https://api.openai.com/v1/items"\n'
                "])\n"
            ),
        ),
        (
            "tests/n18v_python_print_source.py",
            (
                "subprocess.run([\n"
                '    "python3", "-c", \'print("curl https://api.openai.com/v1/items")\'\n'
                "])\n"
            ),
        ),
        (
            "tests/n18v_env_split_echo.py",
            'subprocess.run(["env", "-S", "echo curl https://api.openai.com/v1/items"])\n',
        ),
        (
            "tests/n18v_env_split_echo.sh",
            'env -S "echo curl https://api.openai.com/v1/items"\n',
        ),
        (
            "tests/n18v_shell_interpreter_echo.sh",
            "bash -c 'echo curl https://api.openai.com/v1/items'\n",
        ),
        (
            "web/tests/n18w_node_script_argument.ts",
            (
                'spawn("node", [\n'
                '  "script.js",\n'
                '  "fetch(\\\'https://api.openai.com/v1/items\\\')",\n'
                "]);\n"
            ),
        ),
        # A configured public base URL is inert until the stored client drives
        # a request, and a later reassignment invalidates that client binding.
        (
            "tests/n18x_httpx_stored_without_request.py",
            (
                'client = httpx.Client(base_url="https://api.openai.com")\n'
                "assert client is not None\n"
            ),
        ),
        (
            "tests/n18y_httpx_reassigned.py",
            (
                'client = httpx.Client(base_url="https://api.openai.com")\n'
                "client = FakeClient()\n"
                'client.get("/v1/items")\n'
            ),
        ),
        (
            "tests/n18y_httpx_instance_reassigned_in_setup.py",
            (
                "class LocalClientTest:\n"
                "    def setUp(self):\n"
                '        self.client = httpx.Client(base_url="https://api.openai.com")\n'
                "        self.client = FakeClient()\n"
                "\n"
                "    def test_items(self):\n"
                '        self.client.get("/v1/items")\n'
            ),
        ),
        (
            "tests/n18y_httpx_nested_shadow_call.py",
            (
                'client = httpx.Client(base_url="https://api.openai.com")\n'
                "def helper():\n"
                "    client = FakeClient()\n"
                '    client.get("/local")\n'
            ),
        ),
        (
            "web/tests/n18y_axios_parameter_shadow.ts",
            (
                'const client = axios.create({ baseURL: "https://api.openai.com" });\n'
                "function helper(client) {\n"
                '  client.get("/local");\n'
                "}\n"
            ),
        ),
        (
            "web/tests/n18y_axios_arrow_parameter_shadow.ts",
            (
                'const client = axios.create({ baseURL: "https://api.openai.com" });\n'
                'const helper = (client) => client.get("/local");\n'
            ),
        ),
        (
            "tests/n18y_httpx_function_scope_shadow.py",
            (
                'client = httpx.Client(base_url="https://api.openai.com")\n'
                "def helper(client):\n"
                "    if ready:\n"
                '        client.get("/local")\n'
            ),
        ),
        # An explicit absolute request target overrides a stored base URL.
        (
            "web/tests/n18z_axios_loopback_override.ts",
            (
                'const client = axios.create({ baseURL: "https://api.openai.com" });\n'
                'await client.get("http://127.0.0.1:4321/health");\n'
            ),
        ),
        (
            "web/tests/n18z_axios_request_loopback_base.ts",
            (
                'await axios.get("/health", {\n'
                '  baseURL: "http://127.0.0.1:4321",\n'
                '  headers: { Referer: "https://cmux.com" },\n'
                "});\n"
            ),
        ),
        (
            "web/tests/n18z_axios_stored_loopback_base_override.ts",
            (
                'const client = axios.create({ baseURL: "https://api.openai.com" });\n'
                'await client.get("/health", { baseURL: "http://127.0.0.1:4321" });\n'
            ),
        ),
        (
            "web/tests/n18z_axios_chained_loopback_base_override.ts",
            (
                'await axios.create({ baseURL: "https://api.openai.com" })'
                '.get("/health", { baseURL: "http://127.0.0.1:4321" });\n'
            ),
        ),
        # A quoted shell command embedded in a Swift terminal-parser fixture is a
        # STRING literal, not a real delay: "sleep 5" must not flag sleep-then-assert.
        (
            "cmuxTests/n19.swift",
            'parser.consume(mark("A") + "sleep 5" + mark("C"))\n#expect(parser.blocks.count == 1)\n',
        ),
        # Same bare-command form in Python source is also a string fixture, not a sleep.
        (
            "tests/n20.py",
            'proc.send("sleep 5\\n")\nassert proc.alive\n',
        ),
        # Deadline-bounded poll whose loop body is several statements deep and the
        # trailing sleep is the LAST statement of the loop (the assert is after the
        # loop). The enclosing `while` must be found regardless of body length.
        (
            "tests/n21.py",
            (
                "        body = ''\n"
                "        deadline = time.time() + 15.0\n"
                "        while time.time() < deadline:\n"
                "            try:\n"
                "                body = fetch()\n"
                "            except Exception:\n"
                "                time.sleep(0.5)\n"
                "                continue\n"
                "            if 'ok' in body:\n"
                "                break\n"
                "            time.sleep(0.3)\n"
                "        _must('ok' in body, body)\n"
            ),
        ),
        # A yield-count loop that already carries a deadline is the allowed
        # deadline-bounded poll; the count only caps spinning.
        (
            "cmuxTests/n22.swift",
            (
                "        for _ in 0..<100 {\n"
                "            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }\n"
                "            if let value = probe() { return value }\n"
                "            await Task.yield()\n"
                "        }\n"
            ),
        ),
        # Draining yields with no condition is a different shape (usually a wait
        # for a non-event) and is not what this rule targets.
        (
            "cmuxTests/n23.swift",
            "        for _ in 0..<100 { await Task.yield() }\n        #expect(sent.isEmpty)\n",
        ),
        # Exiting only on cancellation does not poll a condition.
        (
            "cmuxTests/n24.swift",
            (
                "        for _ in 0..<256 {\n"
                "            if Task.isCancelled { return }\n"
                "            await Task.yield()\n"
                "        }\n"
            ),
        ),
        # A loop that uses its index is doing per-iteration work, not polling.
        (
            "cmuxTests/n25.swift",
            (
                "        for step in 0..<300 {\n"
                "            if step == 150 { break }\n"
                "            await Task.yield()\n"
                "        }\n"
            ),
        ),
        # The same shape outside Swift is out of scope for this rule.
        (
            "tests/n26.py",
            "for _ in range(100):\n    if ready():\n        break\n    await asyncio.sleep(0)\n",
        ),
        # A yield-count poll that lives in a string fixture is not code.
        (
            "cmuxTests/n27.swift",
            'let source = "for _ in 0..<100 { if ready { break }; await Task.yield() }"\n',
        ),
        # A duration word only in the assertion's message measures nothing (a movie track's span).
        (
            "cmuxTests/n28.swift",
            '#expect(abs(seen.seconds - Double(frames) / 120) < 0.02, "duration \\(seen.seconds) s")\n',
        ),
        (
            "tests/n29.py",
            'assert span < 5, "the duration was off"\n',
        ),
        # A one-line helper that declares a settle sleep runs nothing where it is written.
        (
            "webviews/test/n31.test.tsx",
            (
                "const settle = () => act(async () => new Promise((resolve) => setTimeout(resolve, 0)));\n"
                "\n"
                "test(\"fits\", () => {\n"
                "  expect(layout(400)).toEqual({ card: 0 });\n"
                "});\n"
            ),
        ),
        # Rust: a test clock moved past the expiry, not waited for.
        (
            "cmux-tui/crates/acpmux/src/chats/n_rs1_tests.rs",
            (
                "fn expired() {\n"
                "    let expires = crate::store::now_ms() + 50;\n"
                "    assert!(live(expires));\n"
                "    crate::store::test_clock::advance(50);\n"
                "    while crate::store::now_ms() < expires {}\n"
                "}\n"
            ),
        ),
        # Rust: a short sleep for distinct stamps, shorter than the instant is ahead; and a sleep
        # inside a fake server's closure, not at the test's own level.
        (
            "cmux-tui/crates/acpmux/src/hub/n_rs2_tests.rs",
            (
                "async fn stamps() {\n"
                "    let cutoff = now_ms() + 1000;\n"
                "    std::thread::sleep(std::time::Duration::from_millis(2));\n"
                "    assert!(untouched(cutoff));\n"
                "}\n"
                "fn hangs() {\n"
                "    let soon = now_ms() + 300;\n"
                "    let hang = Arc::new(move |request: &str| {\n"
                "        std::thread::sleep(Duration::from_secs(4));\n"
                "        mint(soon)\n"
                "    });\n"
                "    assert_eq!(run(hang), Ok(3));\n"
                "}\n"
            ),
        ),
        # Rust: an unlock before the close, and a close followed by other work, not a probe.
        (
            "cmux-tui/crates/acpmux/src/hub/n_rs3_tests.rs",
            (
                "fn unlocked() {\n"
                "    assert_eq!(unsafe { libc::flock(host.as_raw_fd(), libc::LOCK_EX) }, 0);\n"
                "    assert_eq!(unsafe { libc::flock(host.as_raw_fd(), libc::LOCK_UN) }, 0);\n"
                "    drop(host);\n"
                "    assert!(dead_now_in(&dirs, \"s1\", \"n1\"));\n"
                "}\n"
                "fn joined() {\n"
                "    assert_eq!(unsafe { libc::flock(runner.as_raw_fd(), libc::LOCK_EX) }, 0);\n"
                "    drop(runner);\n"
                "    daemon.join().unwrap();\n"
                "    assert!(stopped.is_ok());\n"
                "}\n"
            ),
        ),
        # Rust: a program written by a child (`cp`), or linked, then run; a copy that is never run.
        (
            "cmux-tui/crates/acpmux/src/n_rs5_tests.rs",
            (
                "fn by_cp() {\n"
                "    let copied = Command::new(\"cp\").arg(\"/bin/sleep\").arg(&program).status();\n"
                "    let child = Command::new(&program).spawn();\n"
                "}\n"
                "fn linked() {\n"
                "    fs::hard_link(exe, &daemon).unwrap();\n"
                "    let child = Command::new(&daemon).spawn();\n"
                "}\n"
                "fn data_only() {\n"
                "    fs::copy(\"/bin/sleep\", &program).unwrap();\n"
                "    let child = Command::new(\"ls\").arg(&program).spawn();\n"
                "}\n"
            ),
        ),
        # Rust product code with no #[cfg(test)] is not a test; nor is a pattern in a string.
        (
            "cmux-tui/crates/acpmux/src/n_rs4.rs",
            (
                "fn waits() {\n"
                "    let soon = now_ms() + 50;\n"
                "    while now_ms() < soon {}\n"
                "}\n"
                "#[cfg(test)]\n"
                "mod tests {\n"
                "    fn text() {\n"
                "        let src = \"let soon = now_ms() + 50; while now_ms() < soon {}\";\n"
                "    }\n"
                "}\n"
            ),
        ),
        # A sleep inside a deadline-bounded Swift `repeat { } while` poll is a poll body.
        (
            "cmuxTests/n30.swift",
            (
                "        repeat {\n"
                "            if ready() { break }\n"
                "            try await Task.sleep(for: .milliseconds(250))\n"
                "        } while ContinuousClock.now < deadline\n"
                "        #expect(ready())\n"
            ),
        ),
        # A clock the test moves by hand, checked for an exact instant, is deterministic.
        (
            "cmux-next-ios/CmuxMobileKit/Tests/KitTests/n31.swift",
            "#expect(clock.now == RecordedClock.at(.milliseconds(150)))\n",
        ),
        # The scaling pattern (cmux#41236): two timings of the same work at N and 4N, bounded only by their ratio.
        (
            "tests/n32.py",
            (
                "def test_scales_linearly(self):\n"
                "    began = time.process_time()\n"
                "    run(n)\n"
                "    took_n = time.process_time() - began\n"
                "    began = time.process_time()\n"
                "    run(4 * n)\n"
                "    took_4n = time.process_time() - began\n"
                "    ratio = took_4n / max(took_n, 1e-9)\n"
                "    self.assertLess(ratio, 8)\n"
                "    self.assertLess(took_4n / took_n, 8)\n"
                "    self.assertLess(took_4n, 8 * took_n)\n"
            ),
        ),
        # A clock difference that only reaches a log line or an assertion's message measures nothing.
        (
            "tests/n33.py",
            (
                "def test_places_all(self):\n"
                "    started = time.perf_counter()\n"
                "    owned = place(job)\n"
                "    took = time.perf_counter() - started\n"
                "    print(f\"place took {took:.2f} s\")\n"
                "    log.info('took %.2f s', took)\n"
                "    self.assertEqual(len(owned), 3, f\"took {took:.2f} s\")\n"
            ),
        ),
        # A name holds a clock difference only in the function that assigned it, and only until it is reassigned.
        (
            "tests/n34.py",
            (
                "def helper():\n"
                "    took = time.perf_counter() - started\n"
                "    return took\n"
                "def test_rows(self):\n"
                "    took = len(rows)\n"
                "    self.assertLess(took, 5)\n"
                "def test_again(self):\n"
                "    self.assertLess(took, 5)\n"
            ),
        ),
        # A bound of 0 on another value, and a timing used as that value's upper bound (a relative check).
        (
            "cmuxTests/n36.swift",
            (
                "    func a() {\n"
                "        let waited = (seen - typed) * 1000\n"
                "        let waited2 = (CACurrentMediaTime() - typed) * 1000\n"
                "        #expect(latency >= 0 && latency <= waited2, \"echo \\(latency) ms\")\n"
                "    }\n"
            ),
        ),
        # A timestamp moved by a constant is an instant, not a measured duration.
        (
            "web/tests/n37.test.ts",
            (
                "const floor = Date.now() + FIVE_HOURS_MS - 1_000;\n"
                "expect(stored).toBeGreaterThanOrEqual(floor);\n"
                "const cutoff = Date.now() - 60_000;\n"
                "expect(stored).toBeGreaterThan(cutoff);\n"
            ),
        ),
        # The scaling ratio with its first timing in an enclosing block and the second in a nested one: both names
        # resolve, so the ratio and the relative bound are still a ratio (not two absolute bounds).
        (
            "web/tests/n39.test.ts",
            (
                "it('scales linearly', () => {\n"
                "  let began = performance.now();\n"
                "  run(n);\n"
                "  const took_n = performance.now() - began;\n"
                "  for (const attempt of [1]) {\n"
                "    const start = performance.now();\n"
                "    run(4 * n);\n"
                "    const took_4n = performance.now() - start;\n"
                "    expect(took_4n / took_n).toBeLessThan(8);\n"
                "    expect(took_4n).toBeLessThan(8 * took_n);\n"
                "  }\n"
                "});\n"
            ),
        ),
        (
            "cmuxTests/n40.swift",
            (
                "    func testScales() {\n"
                "        let clock = ContinuousClock()\n"
                "        let first = clock.now\n"
                "        run(n)\n"
                "        let tookN = clock.now - first\n"
                "        do {\n"
                "            let begin = clock.now\n"
                "            run(4 * n)\n"
                "            let took4N = clock.now - begin\n"
                "            XCTAssertLessThan(took4N, tookN * 8)\n"
                "        }\n"
                "    }\n"
            ),
        ),
        # A nested `let took` hides the outer timing only inside its block: after the block the outer name is the
        # one in scope again, and inside it the shadowing count is no duration.
        (
            "web/tests/n41.test.ts",
            (
                "it('counts', () => {\n"
                "  const took = performance.now() - began;\n"
                "  {\n"
                "    const took = rows.length;\n"
                "    expect(took).toBeLessThan(5);\n"
                "  }\n"
                "});\n"
            ),
        ),
        # Two fixed instants: their difference is a configured span, not a measured one.
        (
            "cmuxTests/n42.swift",
            (
                "    func testSpan() {\n"
                "        let epoch = Date(timeIntervalSince1970: 0)\n"
                "        let later = Date(timeIntervalSince1970: 10)\n"
                "        let span = later.timeIntervalSince(epoch)\n"
                "        XCTAssertLessThan(span, 11)\n"
                "        let span2 = Date(timeIntervalSince1970: 5).timeIntervalSince(Date(timeIntervalSince1970: 0))\n"
                "        XCTAssertLessThan(span2, 6)\n"
                "    }\n"
            ),
        ),
        # "sleep" in a regex literal or a string the test reads is no sleep (vm-image-cmux-vm-commands.test.ts).
        (
            "web/tests/n43.test.ts",
            (
                "  const wait = bake.acpmuxHarnessChecksDoneCommand();\n"
                "  expect(wait).not.toMatch(/sleep (?!1;)\\d/);\n"
                "  expect(wait).toContain(\"sleep(1)\");\n"
            ),
        ),
        # A backslash before an f-string's doubled brace escapes nothing (`rf"\\{{?{name}"`): the line's parentheses
        # close on it, so a docstring and a curl fixture string below are not read as one network call.
        (
            "tests/n44.py",
            (
                "    own = any(re.search(rf\"\\$\\{{?{name}\\b\", command) for name in own_vars)\n"
                "    \"\"\"A `curl --retry-all-errors` against our own endpoint retries until its\n"
                "    caller's deadline.\"\"\"\n"
                "        ('curl --retry 3 --retry-all-errors https://gh-events.cmux.com/a\\n', False),\n"
            ),
        ),
        # A timing checked only to be positive: no bound on how long it took.
        (
            "web/tests/n38.test.ts",
            (
                "  const started = performance.now();\n"
                "  const perKey = (performance.now() - started) / presses;\n"
                "  expect(perKey).toBeGreaterThan(0);\n"
            ),
        ),
        (
            "cmuxTests/n35.swift",
            (
                "    func a() {\n"
                "        let took = clock.now - start\n"
                "        print(took)\n"
                "    }\n"
                "    func b() {\n"
                "        XCTAssertLessThan(took, 3)\n"
                "    }\n"
            ),
        ),
    ]

    failures: list[str] = []

    for name, src, expected in positives:
        findings = scan_text(name, src)
        if scan_git_fixture_exit_traps(name, src) != [
            f for f in findings if f.rule == RULE_GIT_FIXTURE_EXIT_TRAP
        ]:
            failures.append(f"EXIT TRAP ONLY {name}: differs from full scan")
        rules = {f.rule for f in findings}
        missing = expected - rules
        if missing:
            failures.append(f"POSITIVE {name}: missing {sorted(missing)} (got {sorted(rules)})")

    for name, src in negatives:
        findings = scan_text(name, src)
        if scan_git_fixture_exit_traps(name, src) != [
            f for f in findings if f.rule == RULE_GIT_FIXTURE_EXIT_TRAP
        ]:
            failures.append(f"EXIT TRAP ONLY {name}: differs from full scan")
        rules = {f.rule for f in findings}
        if rules:
            failures.append(f"NEGATIVE {name}: unexpected {sorted(rules)}")

    failures += _isolated_import_self_test()
    # Check the narrow file inventory too: default and explicit roots, overlapping
    # roots, package Tests filtering, Rust-only roots, and an ignored directory.
    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        shell = 'source "./lib/git-fixture.sh"\ntrap cleanup EXIT\n'
        for rel in ("tests/trap.sh", "scripts/cmux-next/tests/trap.sh",
                    "Packages/P/Tests/trap.sh", "Packages/P/Sources/trap.sh",
                    "cmux-tui/crates/trap.sh", "tests/node_modules/trap.sh",
                    "tests/trap.py", "scripts/other/tests/trap.sh"):
            path = root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(shell)
        for roots in (DEFAULT_ROOTS, GIT_FIXTURE_ONLY_ROOTS,
                      ("tests", "tests/trap.sh", "Packages", "cmux-tui/crates")):
            expected = [f for f in collect_findings(root, roots) if f.rule == RULE_GIT_FIXTURE_EXIT_TRAP]
            actual = collect_findings(root, roots, exit_traps_only=True)
            if actual != expected or not expected:
                failures.append(f"EXIT TRAP ONLY ROOTS {roots}: {actual!r} != {expected!r}")
        if not collect_findings(root, ("tests/trap.sh",), exit_traps_only=True):
            failures.append("EXIT TRAP ONLY: explicit shell file was missed")
    failures += _allowlist_self_test()
    failures += _attribution_self_test()
    failures += _lookahead_scaling_self_test()
    regex_failures, regex_cases, parser_summary = _regex_after_token_self_test(strict)
    failures += regex_failures
    print(f"regex-after-token against the parser's ranges: {parser_summary}")
    isolated_fixtures = 6

    if failures:
        print("self-test FAILED:")
        for failure in failures:
            print(f"  - {failure}")
        return 1

    attribution = len(ATTRIBUTION_FIXTURES) + len(ATTRIBUTION_GUARDS)
    total = len(positives) + len(negatives) + isolated_fixtures + attribution + regex_cases
    print(f"self-test OK: {len(positives)} positive + {len(negatives)} negative fixtures, "
          f"{isolated_fixtures} isolated-import fixtures, {attribution} function-attribution fixtures, "
          f"{regex_cases} regex-after-token cases and the per-function allowlist cases passed ({total} total)")
    return 0


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def _resolve_roots(repo_root: pathlib.Path, roots: Optional[list[str]]) -> tuple[str, ...]:
    return tuple(roots) if roots else DEFAULT_ROOTS


GUARD_CHECK_RESULTS_ENV = "CMUX_GUARD_CHECK_RESULTS"


def report_guard_checks(active: list[Finding]) -> None:
    """One red guard check per active (path, rule), in the guard runner's "<passed 0|1><TAB><check>" format.

    guards_new_reds.py compares "<step> :: <check>" entries, so a finding the base also has is excused and a new one
    is the change's. With only the step's verdict, a base already red on this step excused every new finding
    (cmux#42416's pages-size-open-bench.sh landed behind test_cargo_locks_explain.py's reds; cmuxterm-hq
    docs/handbook/base-red-excused-for-ever.md). No line numbers: an edit above a finding must not make it new."""
    path = os.environ.get(GUARD_CHECK_RESULTS_ENV, "")
    if not path:
        return
    with open(path, "a", encoding="utf-8") as handle:
        for rel, rule in sorted({(finding.path, finding.rule) for finding in active}):
            handle.write(f"0\t{rel}: {rule}\n")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument(
        "--repo-root",
        default=pathlib.Path.cwd(),
        type=pathlib.Path,
        help="repository root to scan (default: cwd)",
    )
    parser.add_argument(
        "--allowlist",
        default=pathlib.Path(DEFAULT_ALLOWLIST),
        type=pathlib.Path,
        help="allowlist file of (path, function, rule) entries",
    )
    parser.add_argument(
        "--roots",
        nargs="+",
        default=None,
        help="override repo-relative roots/globs to scan",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="exit non-zero if any non-allowlisted finding exists (with --self-test: if any parsed case is unresolved)",
    )
    parser.add_argument(
        "--write-allowlist",
        action="store_true",
        help="regenerate the allowlist from the current findings",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="emit findings as JSON",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="run built-in detector fixtures and exit",
    )
    parser.add_argument(
        "--git-fixture-exit-trap-only",
        action="store_true",
        help="scan only git-fixture-exit-trap (for its dedicated fixture guard)",
    )
    parser.add_argument(
        "--guard-checks",
        action="store_true",
        help=f"append each active (path, rule) as a red check to ${GUARD_CHECK_RESULTS_ENV} (the guard runner's file)",
    )
    args = parser.parse_args(argv)

    if args.git_fixture_exit_trap_only and args.write_allowlist:
        parser.error("--git-fixture-exit-trap-only cannot regenerate the full allowlist")
    if args.self_test:
        return _self_test(args.strict)

    repo_root = args.repo_root.resolve(strict=False)
    allowlist_path = (
        args.allowlist if args.allowlist.is_absolute() else repo_root / args.allowlist
    )
    roots = _resolve_roots(repo_root, args.roots)

    findings = collect_findings(repo_root, roots, exit_traps_only=args.git_fixture_exit_trap_only)
    if args.roots is None:
        findings += [
            finding
            for finding in collect_findings(repo_root, GIT_FIXTURE_ONLY_ROOTS,
                                            exit_traps_only=args.git_fixture_exit_trap_only)
            if finding.rule in GIT_FIXTURE_RULES
        ]
        if not args.git_fixture_exit_trap_only:
            findings += collect_predictable_tmp_extra_findings(repo_root)
            if args.strict:
                findings += collect_isolated_import_findings(repo_root, ("tests", *GIT_FIXTURE_ONLY_ROOTS))

    try:
        entries = load_allowlist_entries(allowlist_path)
    except ValueError as exc:
        print(f"Error reading allowlist: {exc}", file=sys.stderr)
        return 2

    # A finding after a slash the lexer could not read names no function: it fails on its own, before any allowlist
    # filtering, and is never written to the allowlist (load_allowlist_entries refuses an entry naming one).
    unresolved = [finding for finding in findings if finding.function.startswith(UNRESOLVED_SCOPE_PREFIX)]
    resolved = [finding for finding in findings if not finding.function.startswith(UNRESOLVED_SCOPE_PREFIX)]

    if args.write_allowlist:
        write_allowlist(allowlist_path, resolved, {entry.key(): entry.reason for entry in entries})
        print(f"Wrote {allowlist_path} with {len({f.key() for f in resolved})} entr(ies)")
        if unresolved:
            print(f"{len(unresolved)} unresolved finding(s) not written: make each slash unambiguous")
        return 0

    allow = {entry.key() for entry in entries}
    active, suppressed = filter_allowlisted(resolved, allow)
    if args.guard_checks:
        report_guard_checks(active)
    # Only a full scan sees every finding an entry could match (--roots narrows it; isolated-import runs with
    # --strict only), so only a full scan judges an entry stale.
    stale: list[AllowlistEntry] = []
    missing: list[AllowlistEntry] = []
    if args.roots is None:
        missing = missing_function_entries(entries, repo_root)
        judged = [
            entry
            for entry in entries
            if (args.strict or entry.rule != RULE_ISOLATED_IMPORT) and entry not in missing
        ]
        stale = stale_entries(judged, findings, repo_root)

    if args.json:
        payload = {
            "active": [f.to_dict() for f in active],
            "suppressed": [f.to_dict() for f in suppressed],
            "stale": [
                {"path": e.path, "function": e.function, "rule": e.rule, "allowlist_line": e.line} for e in stale
            ],
            "missing_function": [
                {"path": e.path, "function": e.function, "rule": e.rule, "allowlist_line": e.line} for e in missing
            ],
            "unresolved": [f.to_dict() for f in unresolved],
            "counts": {
                "active": len(active),
                "suppressed": len(suppressed),
                "stale": len(stale),
                "missing_function": len(missing),
                "unresolved": len(unresolved),
                "total": len(findings),
            },
        }
        print(json.dumps(payload, indent=2))
    else:
        for finding in active:
            print(finding.format())
        for finding in unresolved:
            where = finding.function[len(UNRESOLVED_SCOPE_PREFIX) + 2 : -1]
            reading, at = where.rsplit(" at ", 1)
            token, fix = (
                ("<", "parenthesize the JSX element or the comparison")
                if reading.startswith("JSX")
                else ("slash", "parenthesize the regex or the division")
            )
            print(
                f"{finding.path}:{finding.line}: {finding.rule} unresolved: the lexer cannot tell whether the {token} "
                f"at {at} starts a {reading}, so the function this finding sits in is unknown; make that {token} "
                f"unambiguous ({fix}): {finding.snippet}"
            )
        for entry in stale:
            print(
                f"{allowlist_path.name}:{entry.line}: stale entry: {entry.path} {entry.function} {entry.rule} "
                "matches no finding; delete it"
            )
        for entry in missing:
            print(
                f"{allowlist_path.name}:{entry.line}: missing function: {entry.path} declares no {entry.function} "
                f"({entry.rule}); name the function its findings sit in, or delete the entry"
            )
        print("")
        print(
            f"test-determinism: {len(active)} active finding(s), "
            f"{len(suppressed)} allowlisted, {len(findings)} total, {len(stale)} stale allowlist entr(ies), "
            f"{len(missing)} naming a missing function, {len(unresolved)} unresolved"
        )
        if (active or stale or missing or unresolved) and not args.strict:
            print("(non-strict mode: not failing. Run with --strict to enforce.)")

    if args.strict and (active or stale or missing or unresolved):
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
