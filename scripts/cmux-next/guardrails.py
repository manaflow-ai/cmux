#!/usr/bin/env python3
"""cmux-next guardrails: refuse new architecture debt in what a push adds; warn on hot paths and owned areas.

Run by the pre-push hook through `prepush-gate.py --pre-push` (and by a plain local `prepush-gate.py`),
never by CI (Lawrence 2026-10-23: no new CI gates, lifted 2026-11-18). Only Swift lines the push ADDS under
Packages/macOS/CmuxNext/Sources count, plus unchanged lines that become debt because the push changed the
line that gives them their context (`struct` -> `class` around a static, a view renamed to a `...Row`, an
edited or deleted deinit in a generic class's body, or a type made generic around the classes in its
extensions, read in every Sources and Tests file that extends it: generic_signature_context) or the comment
that escaped them (a deleted or reworded `// <rule>-allow:` line).
Per file and rule it is a count ratchet: an added match is new only when the same file does not remove as
much debt (judged on the base text with the same context and escape rules, so editing a line that already
has debt adds none, and a removed escaped line does not pay for an unescaped one), and an added line whose
text another file removes as debt is a move. Only the push's own commits count (push_range.py, the same
range the gate's scanners and the arch ratchet judge): lines a push only brings in from origin/feat-cmux-next
(a merge or rebase onto it) never count. A merge is judged over the upstream it merged, less what the branch's
old remote head already had over the upstream it started from (check_own), so an upstream removal of debt never
pays for the branch's own. Base debt never blocks a push
(plans/cmux-next/codebase-health.md has the counts). A rule another check already refuses before the push is
not repeated here (sleeps: check-concurrency.sh; assumeIsolated: crash_ratchet.py's ban); a rule shared with
a CI check reads that check's own definition (unchecked-sendable: crash_ratchet.py's class and escape;
app-size: count-swift-code-lines.py's lexer).

Refusals (rules below, `--list` prints them): each names the rule, why, the right pattern and its escape.
Skip once: CMUX_GUARDRAILS_SKIP_REASON="<rule>[,<rule>]: <why>" skips only the named line rules; say it in
your report.
A rule (or warning check) that raises is not applied to that push and prints a `guardrails` warning that names
it; the other rules still run and refuse (fail open per check, so one broken rule never switches off the rest).

Arch ratchet (one entry, one report): run_push() also runs scripts/cmux-next/arch-ratchet.py, next to this file,
on a thread (start_ratchet() starts it early so it runs beside prepush-gate's scanners). It holds the counts of
plans/cmux-next/arch-ratchet.json (arch_counts.py defines them): stateful singletons and file-scope globals,
global mutable statics, MainActor.assumeIsolated outside seam adapters, app Notification.Name broadcasts,
observer sites, layer edges. Those concerns have no line rule here, so there is one definition and one escape
per concern: the dated exception file in plans/cmux-next/arch-exceptions/ (CMUX_GUARDRAILS_SKIP_REASON does not skip them, and no
inline marker hides them).
Warnings (never refuse):
  perf-hot  the push changes a function marked `// perf-hot: <budget> <path-id>` (in the comment block above
            its declaration, trailing on the declaration line, or trailing on the `{` line of a wrapped
            signature); names the bench from scripts/cmux-next/perf-hot-benches.json to run before and after
            on the fleet. A marker the push touches that marks no declaration warns too.
  owner     the push touches an area in plans/cmux-next/OWNERS.md; names the owner and the doc to read. On a
            local push, the live session holding it now (owner_live.py) is named and sent the push.

`app-size` is a net count over the push, not a per-line rule, in source lines as CI's check-app-size.sh --base
counts them (count-swift-code-lines.py's lexer: blank and comment lines never count, either way). It refuses
when the root (top-level AppDelegate, CmuxNextApp and AppServices(+X).swift) adds more than ROOT_BUDGET lines per
push (lines moved into it from feature files count; lines moved out of it into other App files are neutral: no
root shrink and no growth), and when a new App file is
neither a move nor the push's one AppServices+<Domain>Host.swift of one-line forwards (outside the budget), so
feature logic does not become wiring by moving into a root file. It warns (never refuses, for now) when the App outside the root or CmuxNextApp as a
whole grows (the same total check-app-size.sh --base computes, a split file's new imports included), with the
bytes added and the package the code goes to. The App total is refused by the arch ratchet's
`app_lines` row instead (arch-ratchet.py; CmuxNextApp physical lines may not rise over a push, since the
reward-hacking audit of 2026-10-30). CI's check-app-size.sh step is continue-on-error and its absolute cap
(app-size-baseline.txt) is below the App's size today.
`app-type`, its own rule (so a fault in its brace scan turns off only it), refuses a new type that is not a move
in an existing App file or in a new App file that passes as a move (the new-file rule's god-file dodge), at any
depth: top-level, a member of an `extension`, or nested with more than PRIVATE_TYPE_MAX source lines (a type's
`extension` blocks in its file count toward its size); a small private or nested helper and `// app-type-allow:`
(on that type only, not the types inside it) pass, and a helper that stops being one is judged whole. It shares
one move pool per push with the new-file rule (move_pools).

  scripts/cmux-next/guardrails.py                    # what HEAD adds over origin/feat-cmux-next
  scripts/cmux-next/guardrails.py --base A --head B   # exactly what B adds over A
  scripts/cmux-next/guardrails.py --list
  scripts/cmux-next/guardrails.py --tree-hits quiet-write,store-scan   # a line rule's hits in the whole tree (base debt)
"""
from __future__ import annotations

import argparse
import bisect
import collections
import concurrent.futures
import dataclasses
import functools
import importlib.util
import itertools
import json
import os
import re
import subprocess
import sys
import threading
import time
import traceback
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, NamedTuple

HERE = Path(__file__).resolve().parent
# The lexical helpers and the generic-class deinit detector check-concurrency.sh's crash-class rule shares.
_SCOPE = importlib.util.spec_from_file_location("cmux_next_swift_scope", HERE / "swift_scope.py")
swift_scope = importlib.util.module_from_spec(_SCOPE)
sys.modules[_SCOPE.name] = swift_scope  # its NamedTuple resolves its module through sys.modules
_SCOPE.loader.exec_module(swift_scope)
code_of, escaped, enclosing_openers = swift_scope.code_of, swift_scope.escaped, swift_scope.enclosing_openers
COMMENT_LINE, ATTRIBUTE, ATTRIBUTE_LINE = swift_scope.COMMENT_LINE, swift_scope.ATTRIBUTE, swift_scope.ATTRIBUTE_LINE

SOURCES = "Packages/macOS/CmuxNext/Sources/"
# The rules read Swift only: the string catalogs under Sources are MBs of JSON per localization push.
SWIFT_SOURCES = f":(glob){SOURCES}**/*.swift"
TESTS = "Packages/macOS/CmuxNext/Tests/"
SWIFT_TESTS = f":(glob){TESTS}**/*.swift"
# The iPhone app's sources (CmuxMobileKit and TabsKit): only the phone-width rule reads them.
IOS_SOURCES = ("cmux-next-ios/CmuxMobileKit/Sources/", "Packages/iOS/CmuxTabsKit/Sources/")
SWIFT_IOS = tuple(f":(glob){prefix}**/*.swift" for prefix in IOS_SOURCES)
# Where a shipped build's settings live: the release and nightly pipelines, the release script, build
# settings files and the app's package manifest.
SHIPPED_BUILD = (".github/workflows/", "scripts/build-sign-upload.sh", "Packages/macOS/CmuxNext/Package.swift")
SHIPPED_BUILD_SPECS = (".github/workflows", "scripts/build-sign-upload.sh", "Packages/macOS/CmuxNext/Package.swift",
                       ":(glob)**/*.xcconfig", ":(glob)**/project.pbxproj")
# The shell scripts plist-missing-file reads (and the workflows, above).
SHELL_SPECS = (":(glob)scripts/**/*.sh",)
APP = SOURCES + "CmuxNextApp/"
UPSTREAM = "refs/remotes/origin/feat-cmux-next"  # full name, never a local branch `origin/...` (push_range.UPSTREAM)
OWNERS = "plans/cmux-next/OWNERS.md"
BENCHES = "scripts/cmux-next/perf-hot-benches.json"
SKIP_ENV = "CMUX_GUARDRAILS_SKIP_REASON"
PERF_HOT = re.compile(r"//\s*perf-hot:\s*(?P<budget>\S+)(?:\s+(?P<path>[\w-]+))?")
DECL = re.compile(r"\b(func|init|deinit|subscript|var)\b")


def load_sibling(name: str, filename: str):
    """The module FILENAME beside this file (the checkout's scripts/cmux-next, or the installed checks snapshot)."""
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(filename))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


git_batch = load_sibling("cmux_next_git_batch", "git_batch.py")
# The crash ratchet's own Swift classifier, escape and bans: the unchecked-sendable rule reads them, never a copy.
ratchet = load_sibling("cmux_next_crash_ratchet", "crash_ratchet.py")


def git_env() -> dict[str, str]:
    """The environment for git: a hook's GIT_INDEX_FILE / GIT_WORK_TREE describe the pushing checkout, not a rev."""
    return {k: v for k, v in os.environ.items() if k not in ("GIT_INDEX_FILE", "GIT_WORK_TREE")}


def git(repo: Path, *args: str, check: bool = True) -> str:
    result = git_batch.run(repo, list(args), env=git_env())
    if check and result.returncode != 0:
        raise SystemExit(f"guardrails: git {' '.join(args)} failed: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout.decode("utf-8", "replace")




@dataclass
class Added:
    """A changed line: an added line (NUMBER is 1-based in head) or a removed one (1-based in base)."""
    path: str
    number: int
    text: str


def escape_window(lines: list[str], index: int) -> list[int]:
    """The 0-based lines whose comment can escape LINES[INDEX] (swift_scope.escaped's window): the line, the
    comment and attribute block directly above it, or (no such block) the previous code line, whose trailing
    comment counts."""
    window = [index]
    j = index - 1
    while j >= 0 and (COMMENT_LINE.match(lines[j]) or ATTRIBUTE_LINE.match(lines[j])):
        window.append(j)
        j -= 1
    if j >= 0 and j == index - 1:
        window.append(j)
    return window


@dataclass
class Version:
    """One side of a changed file: its lines and the 1-based lines the push changed on that side.

    TOUCHED is CHANGED plus, around each hunk that is empty on one side (a pure deletion or insertion), the
    unchanged line before and after it, marked on both sides: a context rule reads it, so a deletion inside a
    class body or a loop still touches its context, and the base side marks the same lines, so old debt there
    pairs with itself. TYPES answers which type names are generic at that side's revision (the generic-class
    rule reads an extension's context with it); without one, only the file's own declarations count.
    MAIN_DEFAULT is whether the file's target is main actor by default (uiSwiftSettings).
    """
    path: str
    lines: list[str]
    changed: set[int]
    touched: set[int] = field(default_factory=set)
    memo: dict = field(default_factory=dict)
    types: "GenericTypes | None" = None
    main_default: bool = True
    observed: "ObservedTypes | None" = None  # the `@Observable` classes at that side's revision (quiet-write)
    all_changed: bool = False  # True when every non-trailing-empty line is in changed (full-tree scan)
    raw_text: str | None = None  # full file text when already available (for necessary-substring pre-checks)


@dataclass
class FileChange:
    path: str
    head_lines: list[str]
    added: list[Added] = field(default_factory=list)
    touched: set[int] = field(default_factory=set)  # head line numbers the push changed (deletions mark their spot)
    removed: list[Added] = field(default_factory=list)  # numbered in base
    base_lines: list[str] = field(default_factory=list)
    is_new: bool = False
    is_deleted: bool = False
    has_perf_hot: bool = False
    memo: dict = field(default_factory=dict)  # per-push results of this file that rules share (app_file)
    head_types: "GenericTypes | None" = None
    base_types: "GenericTypes | None" = None
    # The unchanged lines around each hunk that is empty on one side, numbered on each side (Version.touched).
    head_anchors: set[int] = field(default_factory=set)
    base_anchors: set[int] = field(default_factory=set)
    head_main: bool = True
    base_main: bool = True
    head_observed: "ObservedTypes | None" = None
    base_observed: "ObservedTypes | None" = None

    @property
    def head(self) -> Version:
        full_tree = bool(self.memo.get("_full_tree_file"))
        key = (full_tree, len(self.added), id(self.head_lines), len(self.head_lines), self.head_main,
               len(self.head_anchors), id(self.head_types), id(self.head_observed))
        cached = self.memo.get("_head_version")
        if cached is not None and cached[0] == key:
            return cached[1]
        changed = set() if full_tree else {a.number for a in self.added}
        version = Version(self.path, self.head_lines, changed, changed | self.head_anchors, types=self.head_types,
                          main_default=self.head_main, observed=self.head_observed,
                          all_changed=full_tree, raw_text=self.memo.get("_raw_text"))
        self.memo["_head_version"] = (key, version)
        return version

    @property
    def base(self) -> Version:
        key = (len(self.removed), id(self.base_lines), len(self.base_lines), self.base_main,
               len(self.base_anchors), id(self.base_types), id(self.base_observed))
        cached = self.memo.get("_base_version")
        if cached is not None and cached[0] == key:
            return cached[1]
        changed = {r.number for r in self.removed}
        version = Version(self.path, self.base_lines, changed, changed | self.base_anchors, types=self.base_types,
                          main_default=self.base_main, observed=self.base_observed)
        self.memo["_base_version"] = (key, version)
        return version


@dataclass
class Rule:
    id: str
    title: str
    why: str
    fix: str
    escape: str | None
    find: Callable[[list[FileChange], collections.Counter], list[Added]]  # (changed files, removed texts) -> hits
    scope: tuple[str, ...] = (SOURCES,)  # path prefixes the rule reads (most rules: Sources only)
    net: bool = False  # a count over the whole push (NetHit buckets), not per added line


# (version, 0-based line) -> (the match is debt there, the 1-based opener lines that make it so)
Keep = Callable[[Version, int], tuple]


@dataclass
class Matcher:
    pattern: re.Pattern
    escape: re.Pattern | None
    keep: Keep | None = None  # context: a static of a class, a store in a row, a generic class without a deinit
    code: Callable[[str], str] = code_of  # the code PATTERN reads (comments dropped, string contents blanked)
    window: Callable[[list[str], int], list[int]] = escape_window  # the lines whose comment can carry ESCAPE
    hits_for: Callable[[Version], dict] | None = None  # whole-file {0-based line: context} map when keep reads one
    precheck: Callable[[str], bool] | None = None  # necessary raw-text condition: False proves 0 hits in the file


def escape_neighbours(lines: list[str], touched: set[int]) -> set[int]:
    """0-based lines whose escape_window() can hold a TOUCHED (1-based) line: the line itself, the line below
    it, and further down while every line from the touched one on is a comment or attribute line (the block
    above the code line it escapes). crash_ratchet.allow_lines() (the line and the one above) is inside."""
    out, walked, n = set(), set(), len(lines)
    for number in touched:
        i = number - 1
        out.add(i)
        out.add(i + 1)
        k = i
        # A block another touched line already walked from k down is in OUT: stop there, so a push that touches
        # every line of a long comment block walks it once, not once per line.
        while 0 <= k < n and k not in walked and swift_scope.comment_or_attribute(lines[k]):
            walked.add(k)
            out.add(k + 1)
            k += 1
    return {i for i in out if 0 <= i < n}


def is_debt(version: Version, index: int, matcher: Matcher) -> tuple[bool, list[int]]:
    """(VERSION's line INDEX is debt: KEEP holds for it and it carries no escape, the 1-based openers KEEP read)."""
    kept, openers = matcher.keep(version, index) if matcher.keep is not None else (True, [])
    if not kept or (matcher.escape is not None and escaped_in(version.lines, index, matcher)):
        return False, openers
    return True, openers


def rejudged(version: Version, matcher: Matcher) -> set[int]:
    """0-based unchanged lines of VERSION that match MATCHER and whose debt the push may have changed: the escape
    window holds a touched line (the push deleted or reworded the `// <rule>-allow:` comment, or put a line
    between it and the code), or, for a context rule, a line KEEP reads is touched (Version.touched): `struct` ->
    `final class` around an old static, a view renamed to `...Row` around an old store reference, an edit or a
    deletion inside a generic class's body."""
    lines = version.lines
    # Only an unchanged line is rejudged, so a version whose every line the push changed (a new file) has none: skip
    # the walk over its escape windows (an 8,600-line new file walked every line once per rule and side).
    if version.all_changed or all(i + 1 in version.changed for i in range(len(lines) - (1 if lines and lines[-1] == "" else 0))):
        return set()

    def matches(index: int) -> bool:
        return (index + 1 not in version.changed and matcher.pattern.search(lines[index]) is not None
                and matcher.pattern.search(matcher.code(lines[index])) is not None)

    found: set[int] = set()
    if matcher.escape is not None and version.touched:
        found.update(index for index in escape_neighbours(lines, version.touched)
                     if matches(index) and any(j + 1 in version.touched for j in matcher.window(lines, index)))
    if matcher.keep is not None and version.touched:
        found.update(index for index in range(len(lines)) if index not in found and matches(index)
                     and any(o in version.touched for o in is_debt(version, index, matcher)[1]))
    return found


def unchanged_pairs(change: FileChange) -> dict[int, int]:
    """{0-based head line: 0-based base line} for every line the push did not change.

    The diff's unchanged lines are the same lines in the same order on both sides, so the n-th unchanged head
    line is the n-th unchanged base line. A final newline adds no line (`text.split("\\n")` leaves a last "").
    """
    def unchanged(lines: list[str], changed: set[int]) -> list[int]:
        count = len(lines) - (1 if lines and lines[-1] == "" else 0)
        return [i for i in range(count) if i + 1 not in changed]

    head = unchanged(change.head_lines, {a.number for a in change.added})
    base = unchanged(change.base_lines, {r.number for r in change.removed})
    if len(head) != len(base):
        raise ValueError(f"{change.path}: the diff leaves {len(head)} lines unchanged at head and {len(base)} at "
                         "base; the diff and the file texts disagree")
    return dict(zip(head, base))


_UNSAFE_ML_LOOKAROUND = re.compile(r"\(\?(?:<[=!]|[=!])[^)]*(?:\\[sWDn]|\[\^)")


@functools.lru_cache(maxsize=128)
def _multiline_pattern(pattern: re.Pattern) -> re.Pattern | None:
    """A re.MULTILINE equivalent of PATTERN for whole-file pre-scanning, or None when anchors prevent it."""
    if (
        (pattern.flags & re.DOTALL)
        or r"\A" in pattern.pattern
        or r"\Z" in pattern.pattern
        or _UNSAFE_ML_LOOKAROUND.search(pattern.pattern)
    ):
        return None
    if pattern.flags & re.MULTILINE:
        return pattern
    return re.compile(pattern.pattern, pattern.flags | re.MULTILINE)


def file_debt(change: FileChange, matcher: Matcher) -> tuple[list[Added], list[Added]]:
    """(head debt, base debt) of one changed file: its changed lines that are debt on their side, plus every
    unchanged line whose debt the push may have changed, judged on both sides.

    An unchanged line rejudged() finds on either side is judged on both: at head it is debt the push leaves, at
    base debt the push takes away, and resolve() pairs the two copies (same text). So an edit that keeps the
    escape or the context (a reworded reason, `final class A {` -> `final class A: Sendable {`) or only touches
    lines next to old unescaped debt (a deleted code line above its comment block, a new class opened around an
    old static of a class) adds none, and only a line that is debt at head and was not at base is new. Judging
    each side's candidates on that side alone counted old debt as new when only the head reached the edit.
    """
    head = change.head
    if change.memo.get("_full_tree_file") and matcher.code is code_of:
        if matcher.precheck is not None:
            raw = _version_raw(head)
            if not matcher.precheck(raw):
                return [], []
        if matcher.hits_for is not None:
            file_hits = matcher.hits_for(head)
            if not file_hits:
                return [], []
            codes = version_code_lines(head)
            search_line = matcher.pattern.search
            escape = matcher.escape
            lines = head.lines
            path = change.path
            n_codes = len(codes)
            return [
                Added(path, idx + 1, lines[idx]) for idx in sorted(file_hits)
                if 0 <= idx < n_codes and search_line(codes[idx]) is not None
                and (escape is None or not escaped_in(lines, idx, matcher))
            ], []
        obs = observation_text(head)
        ml_pat = _multiline_pattern(matcher.pattern)
        if ml_pat is not None:
            m = ml_pat.search(obs.code)
            if m is None:
                return [], []
            codes = version_code_lines(head)
            starts = obs.starts
            n_lines = len(codes)
            search_line = matcher.pattern.search
            lines = head.lines
            path = change.path
            head_debt: list[Added] = []
            while m is not None:
                idx = obs.line(m.start())
                if search_line(codes[idx]) is not None and is_debt(head, idx, matcher)[0]:
                    head_debt.append(Added(path, idx + 1, lines[idx]))
                nxt = idx + 1
                if nxt >= n_lines:
                    break
                m = ml_pat.search(obs.code, starts[nxt])
            return head_debt, []
        codes = version_code_lines(head)
        search_line = matcher.pattern.search
        lines = head.lines
        path = change.path
        return [
            Added(path, idx + 1, lines[idx])
            for idx, c in enumerate(codes)
            if search_line(c) is not None and is_debt(head, idx, matcher)[0]
        ], []
    base = change.base
    # A push repeats lines (`}`, blank lines, a pasted block): search each distinct text once per rule.
    hit = {t for t in {line.text for line in change.added + change.removed} if matcher.pattern.search(matcher.code(t))}
    head_debt = [a for a in change.added if a.text in hit and is_debt(head, a.number - 1, matcher)[0]]
    base_debt = [r for r in change.removed if r.text in hit and is_debt(base, r.number - 1, matcher)[0]]
    head_lines, base_lines = rejudged(head, matcher), rejudged(base, matcher)
    if not head_lines and not base_lines:
        return head_debt, base_debt
    to_base = unchanged_pairs(change)
    to_head = {b: h for h, b in to_base.items()}
    for h, b in sorted({(h, to_base[h]) for h in head_lines} | {(to_head[b], b) for b in base_lines}):
        if head.lines[h] != base.lines[b]:
            raise ValueError(f"{change.path}: unchanged head line {h + 1} is not base line {b + 1}")
        if is_debt(head, h, matcher)[0]:
            head_debt.append(Added(change.path, h + 1, head.lines[h]))
        if is_debt(base, b, matcher)[0]:
            base_debt.append(Added(change.path, b + 1, base.lines[b]))
    return head_debt, base_debt


ACCESS_WORDS = re.compile(r"\b(public|package|internal|private|fileprivate|open)\s+(?!\()|\b(public|package|internal)\s+import\b")


def debt_key(text: str) -> str:
    """The text two debt lines are compared by: stripped, with access modifiers dropped, so a line that moved
    to another module and only gained `package` or `public` (a git mv into a package) pairs with its old self."""
    return re.sub(r"\s+", " ", ACCESS_WORDS.sub(lambda m: "import " if m.group(2) else "", text)).strip()


def resolve(found: list[tuple[list[Added], list[Added]]]) -> list[Added]:
    """New debt from each file's (head debt the push changed, base debt the push changed), in file order.

    1. In a file, a head line pairs with a base line of the same text (unchanged, re-indented, context kept).
    2. A head line pairs with a base line of the same text in another file (a move).
    3. In a file, each base debt line left pays for one head line left (an edit of a line that already had the
       debt: a changed initializer, an added conformance). It is a count ratchet per file.
    A base line pays once: a line paired by a move never pays again in its own file. A move takes its line from
    the file with the most base debt to spare (then the first in path order), so an edit there still has its own.
    """
    if all(not removed for _, removed in found):
        return [line for added, _ in found for line in added]
    left_added: list[list[Added]] = []
    pools: list[collections.Counter] = []
    for added, removed in found:
        pool = collections.Counter(debt_key(r.text) for r in removed)
        rest = []
        for line in added:
            key = debt_key(line.text)
            if pool[key] > 0:
                pool[key] -= 1
            else:
                rest.append(line)
        left_added.append(rest)
        pools.append(pool)
    for i, rest in enumerate(left_added):
        still = []
        for line in rest:
            key = debt_key(line.text)
            sources = [j for j, pool in enumerate(pools) if j != i and pool[key] > 0]
            source = max(sources, key=lambda j: (sum(pools[j].values()) - len(left_added[j]), -j), default=None)
            if source is None:
                still.append(line)
            else:
                pools[source][key] -= 1
        left_added[i] = still
    hits = []
    for rest, pool in zip(left_added, pools):
        hits += rest[sum(pool.values()):]
    return hits


def escaped_in(lines: list[str], index: int, matcher: Matcher) -> bool:
    """MATCHER's escape in a comment of its window around LINES[INDEX]."""
    return any(matcher.escape.search(lines[j]) for j in matcher.window(lines, index))


def matcher_rule(matcher: Matcher) -> Callable[[list[FileChange], collections.Counter], list[Added]]:
    def find(changes: list[FileChange], moved: collections.Counter) -> list[Added]:
        return resolve([file_debt(c, matcher) for c in changes])
    find._fast_tree_ok = (  # type: ignore[attr-defined]
        matcher.code is code_of
        and (matcher.hits_for is not None or _multiline_pattern(matcher.pattern) is not None)
    )
    return find


def line_rule(pattern: str, escape: str | None) -> Callable[[list[FileChange], collections.Counter], list[Added]]:
    marker = re.compile(r"//\s*" + re.escape(escape) + r"\s*\S") if escape else None
    return matcher_rule(Matcher(re.compile(pattern), marker))


ROW_STRUCT = re.compile(r"\bstruct\s+(\w*(Row|Cell|Tile|Gap|Item)(View)?)\b[^{]*:\s*[^{]*\bView\b")
ROW_STORE = re.compile(
    r"@(ObservedObject|EnvironmentObject|StateObject|Bindable)\b|@Environment\(\s*\w+\.self\s*\)"
    r"|^\s*(?:(?:private|fileprivate|internal|public|package)\s+)?(?:let|var)\s+\w+\s*:\s*(?:any\s+)?"
    r"\w*(Store|ViewModel|Coordinator|Controller|Manager|Service|Runtime)\b")
ROW_ALLOW = re.compile(r"//\s*row-snapshot-allow:\s*\S")


def row_spans(version: Version) -> list[tuple[int, int]]:
    """(declaration line, closing line), 1-based, of each SwiftUI row type (`...Row`, `...Cell`, `...Gap`)."""
    if "rows" in version.memo:
        return version.memo["rows"]
    lines, spans = version.lines, []
    for index, line in enumerate(lines):
        if not ROW_STRUCT.search(line) or not ROW_STRUCT.search(code_of(line)):
            continue
        depth, started = 0, False
        for j in range(index, len(lines)):
            for c in code_of(lines[j]):
                if c == "{":
                    depth += 1
                    started = True
                elif c == "}":
                    depth -= 1
            if started and depth <= 0:
                spans.append((index + 1, j + 1))
                break
    version.memo["rows"] = spans
    return spans


def in_row(version: Version, index: int) -> tuple[bool, list[int]]:
    for first, last in row_spans(version):
        if first < index + 1 <= last:
            return True, [first]
    return False, []


# ---------------------------------------------------------------- app-size
# CmuxNextApp ends as the composition root only (cmuxApp, AppDelegate, AppServices wiring: about 5-10k lines,
# plans/cmux-next/perf-lead.md "Architecture targets"); every edit in it re-emits the whole module. A line here is
# a source line as check-app-size.sh --base counts it (count-swift-code-lines.py's lexer: blank and comment lines
# do not count), so a comment such as a `// main-proof:` reason is neither growth nor credit.
#
# The values and the refuse-or-warn split below are agreed by the Performance Lead (session cmux-4f) with session
# cmux-b6 (2026-10-23): ROOT_BUDGET 30, HOST_FILE_MAX 30, MOVE_RUN 3, MOVE_SHARE 0.8; the root budget and the
# new-file rules refuse; net growth of the App outside the root (`other`, which replaces the `app-grow` warning) and
# of the App total (`total`) is a warning that prints the bytes added and the package the code goes to (NetHit.warn).
# Revisit: turn the growth warning into a refusal once cmux-next-arch-targets has moved the large domains out of
# CmuxNextApp (until then about two of every three App pushes grow a feature file, below). The perf cron arch report
# is the backstop meanwhile: it opens the regression issue when the App line count rises. Measured on
# origin/feat-cmux-next up to 2952080b0a5 with CI's lexer and app_size as of the commit "fix(guardrails app-size):
# moves are credited from lines the push really lost, on whole blocks, with imports out of the moved share" (before
# credit_moves matched a generic line to its neighbour and a `}` to an opener in its run, and before phase 2 took
# phase 1's renames):
# - ROOT_BUDGET: the wiring of a few domains per push (a stored instance, its construction, passing it on), never
#   their logic; the `total` warning asks the same push to pay for it with an App shrink. Measured per push, the
#   unit the rule limits: the 1243 `git push`es to feat-cmux-next from 2026-10-20 00:00Z to 2952080b0a5 (GitHub's
#   repository activity API, activity_type push, each push's before..after through this rule's own root count;
#   PR merges land on GitHub, where no pre-push hook runs). 54 pushes changed root files, 52 of them landing more
#   than one first-parent commit: net root growth p50 +2, p95 +16, max +41; 53 of 54 are within +30. The one over
#   (705557dc225..95b7af279ab, +41, three commits) is folder and harness logic in AppServices+WorkContext.swift
#   (4aa19112632), not wiring.
# - HOST_FILE_MAX: one domain's Host protocol forwards, one member per line; a larger Host protocol is a sign that
#   the domain still reaches into the App. No AppServices+<Domain>Host.swift exists yet; the four `*Host` protocols
#   in Sources have 4 to 9 members (BrowserRestoredSessionHost 9), so 30 lines (the opener, its imports and attribute
#   and its `}` included) is about 3x the largest known Host; a bigger domain splits into two Host files over two
#   pushes.
# - MOVE_RUN: one or two lines in a row that match removed text can be chance (`let x = 0`, a shared call); a
#   moved block is longer. Over the last 1500 Sources commits to 2952080b0a5, each against its first parent, with
#   app_size's own share (credit_moves over lost_lines, imports out of both counts): of 133 new files git calls a
#   >= 90% rename, 132 reach MOVE_SHARE at runs of 2 or 3, 129 at 4, 122 at 5; of 1781 plain new files the p95
#   credited share is 0.17 at 2, 0.14 at 3, 0.08 at 4. 3 is the longest run that still credits every near-pure
#   move run 2 credits.
# - MOVE_SHARE: a git mv or a split also edits some lines (a renamed type, a changed access level); a mostly
#   unchanged file is still a move, not new code. Same commits and share at MOVE_RUN 3: 0.8 passes 132 of 133
#   renames >= 90% similar and 15 of 30 at 80-89%, and passes 22 of 1781 plain new files (splits git does not see
#   as renames); 0.7 would pass 25 of 30 at 80-89% and 28 plain new files.
# - MOVE_GENERIC_PER_LINE: a moved specific line usually closes one or two blocks (`}` of an `if` and of its
#   function); generic lines beyond that are not explained by the run's specific lines.
# - The `other` and `total` buckets as warnings: of the last 600 first-parent App commits (2026-10-20..23, each
#   against its first parent), 404 grew feature App files (net +14726 source lines against -2417 shrinks); the App grew +12500 source lines in those four days. A refusal would stop
#   about two of every three App pushes of that period until they move lines out, so it waits for the domain moves.
# A source line is the unit (CI's unit): joining statements onto one line lowers the count without removing code,
# a count dodge this rule cannot see; review rejects it.
ROOT_BUDGET = 30  # source lines of wiring the root may add per push, moved-in lines included
HOST_FILE_MAX = 30  # source lines of the push's one new `AppServices+<Domain>Host.swift`, all one-line forwards
MOVE_RUN = 3  # a moved line counts only in a run of this many consecutive moved source lines
MOVE_SHARE = 0.8  # a new file is a move (git mv, split) when this share of its non-import source lines is moved
MOVE_GENERIC_PER_LINE = 2  # generic lines a run credits per specific moved line (closing braces of nested blocks)
ROOT_FILE = re.compile(r"^(AppDelegate|CmuxNextApp|AppServices)(\+[A-Za-z0-9]+)?\.swift$")  # top level of the App
HOST_FILE = re.compile(r"^AppServices\+[A-Z][A-Za-z0-9]*Host\.swift$")
HOST_DECL = re.compile(r"^\s*(@\w+\s+)*extension\s+AppServices\s*:[^{]*\b[A-Z]\w*Host\b")
IMPORT_LINE = re.compile(r"^\s*(@\w+\s+)*((public|package|internal|private|fileprivate)\s+)?import\s+\S")
# A Host member: one declaration (KIND); its body, if any, is one brace pair on the same line (checked in host_problem).
HOST_MEMBER = re.compile(r"^(@\w+(\([^)]*\))?\s+)*((public|package|internal|private|fileprivate|nonisolated|static|class|"
                         r"final|override|dynamic)\s+)*(?P<kind>func|var|let|subscript|typealias)\b")
# Bare keywords of a generic line: with braces, punctuation, numbers and attributes they make `}`, `} else {`,
# `return nil`, `return 0`, `@MainActor`, lines that match a removed line of almost any file.
GENERIC_WORDS = frozenset(("else", "return", "break", "continue", "default", "nil", "true", "false", "self", "try",
                           "await", "throws", "async", "case", "fallthrough", "in", "do"))
TOKEN = re.compile(r"@?\w+|\S")
# A type declaration (lead decision (b), 2026-10-23; `app-type`): a new one in an existing App file, or in a new
# App file that passes as a move, is held to the new-file rule, so the refusal of a new file does not send its type
# into a god file (CLAUDE.md: one major type per file, nested types included). An `extension` is not a type, but
# its block counts toward the size of the type it extends in the same file; a private or fileprivate helper of
# PRIVATE_TYPE_MAX source lines or fewer, and a type nested in another type's body that is that small, stay with
# the type they serve (CLAUDE.md's "small, closely-bound helpers").
TYPE_DECL_BODY = (rf"(({ATTRIBUTE}|public|package|internal|private|fileprivate|final|open|nonisolated|"
                  r"indirect|distributed)\s+)*(?P<kind>struct|class|enum|actor|protocol)\s+"
                  # `class func`, `class var` and the like declare a member, not a type
                  r"(?!(func|var|let|subscript|init|deinit|typealias|override|final|static|dynamic|required|"
                  r"convenience|nonisolated|public|package|internal|private|fileprivate|open)\b)"
                  r"(?P<name>[A-Za-z_]\w*)")
TYPE_DECL = re.compile("^" + TYPE_DECL_BODY)  # on one statement's code (type_scan's code text, split at `;`)
# may_add_type's cheap test on raw added lines: a declaration after a block comment or an earlier `;` statement
# too. It may over-match (a comment's words); the scan then decides.
TYPE_DECL_ANYWHERE = re.compile(r"(?:^|[;/])\s*" + TYPE_DECL_BODY)
TYPE_ALLOW = re.compile(r"//\s*app-type-allow:\s*\S")
TYPE_ESCAPE = "// app-type-allow: <why this type must share its file>"
PRIVATE_TYPE_MAX = 15  # the lead's value (decision (b)): source lines of a private helper type kept in its file
# A declaration that names the brace scope it opens (type_decls), so a nested type's name is qualified by it.
SCOPE_DECL = re.compile(rf"^(({ATTRIBUTE}|(public|package|internal|private|fileprivate)(\(\w+\))?|final|open|"
                        r"nonisolated|static|class|override|mutating|nonmutating|convenience|required|lazy|dynamic|"
                        r"distributed|weak|unowned)\s+)*(?P<kind>extension|func|init|deinit|subscript|var|let|case|"
                        r"typealias|associatedtype|import)\b\s*(?P<name>[A-Za-z_][\w.]*)?")
# A base type that may be a small helper (indented, so nested, or private): only then can a push that adds no
# type declaration line still grow a helper past its exemption, so only then does app-type scan the file.
HELPER_TYPE = re.compile(r"^(?:[ \t]+|[^\n]*\b(?:private|fileprivate)\b[^\n]*?)\b(?:struct|class|enum|actor|protocol)"
                         r"[ \t]+[A-Za-z_]", re.M)
# The type scan's tokens per lexer mode: only what can change the mode or the brace depth, so type_scan jumps
# between them with re.search instead of stepping through every character in Python.
CODE_TOKENS = re.compile(r'//|/\*|(?P<hashes>#*)(?P<quote>"""|")|(?P<xregex>#+)/|/|[{}]')
INTERP_TOKENS = re.compile(r'//|/\*|(?P<hashes>#*)(?P<quote>"""|")|(?P<xregex>#+)/|/|[{}()]')
BLOCK_TOKENS = re.compile(r"/\*|\*/")
# A bare regex literal `/.../` (SE-0354): no space after the opening `/` or before the closing one, on one line;
# an escape or a character class may hold a `/`.
BARE_REGEX = re.compile(r"/(?![\s/*])(?:\\.|\[(?:\\.|[^\]\\])*\]|[^/\\\[])+(?<!\s)/")
REGEX_KEYWORDS = frozenset(("return", "case", "in", "where", "throw", "try", "await", "if", "guard", "while", "else",
                            "is", "as", "switch"))
DESIGN = "plans/cmux-next/architecture-refactor-DESIGN.md section 4, \"Destination map\""


@functools.cache
def swift_lexer() -> Callable[[str], list[bool]]:
    """CI's lexer, count-swift-code-lines.py's `source_line_flags`, from next to this file, loaded on first use.

    One lexer, not a copy: the hook runs the installed copy of scripts/cmux-next, which holds both files. Only
    app-size reads it, so it loads inside that rule: a lexer that does not load (CI owns that file) turns off
    app-size alone through check()'s per-rule fail open, never this module and every rule with it. A failed load
    is not cached; the next push tries again.
    """
    spec = importlib.util.spec_from_file_location("cmux_next_count_swift_code_lines",
                                                  Path(__file__).with_name("count-swift-code-lines.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.source_line_flags


# A file with none of these has no block comment, multi-line string or extended regex literal, so a line's kind is its
# own: a source line is one that is not blank and does not start with `//` (checked against CI's lexer on all 2738
# App blobs of the 296 replayed pushes and the tip: identical; 2681 of them are plain, 98 % of the bytes).
MULTILINE_MARKERS = ("/*", '"""', "#/")
LEX_CACHE: dict = {"dir": None}  # check() sets the per-repository cache directory of lexed blobs (or None)
LEX_CACHE_VERSION = "1"  # bump when count-swift-code-lines.py's line rules change


def lex_cache_dir(repo: Path) -> Path | None:
    """<git common dir>/cmux-guardrails/lex-<version>: CI's lexer's flags of a blob, keyed by its object id (a
    rebase or a retried push reuses them), or None when the common dir is not found (no cache, fail open). Read from
    the .git entry, not a git process (check() runs a fixed number of them)."""
    try:
        dot = repo / ".git"
        if not dot.exists() and (repo / "objects").is_dir() and (repo / "HEAD").is_file():
            common = repo  # a clone with no work tree (a bare mirror): REPO is its git dir, the common dir
        elif dot.is_dir():
            common = dot
        else:
            gitdir = Path(dot.read_text().split("gitdir:", 1)[1].strip())
            gitdir = gitdir if gitdir.is_absolute() else repo / gitdir
            link = gitdir / "commondir"
            common = (gitdir / link.read_text().strip()) if link.is_file() else gitdir
        return common.resolve() / "cmux-guardrails" / f"lex-{LEX_CACHE_VERSION}"
    except (OSError, IndexError, ValueError):
        return None


def in_diff_scope(path: str) -> bool:
    """PATH is one of check()'s diff pathspecs (SWIFT_SOURCES, SWIFT_TESTS, SWIFT_IOS, SHIPPED_BUILD_SPECS,
    SHELL_SPECS), so its blobs are read while the content diff runs. A path this misses is read after the diff
    (check()'s late read)."""
    return ((path.startswith((SOURCES, TESTS, *IOS_SOURCES)) and path.endswith(".swift"))
            or path.startswith(".github/workflows/")
            or (path.startswith("scripts/") and path.endswith(".sh"))
            or path in ("scripts/build-sign-upload.sh", "Packages/macOS/CmuxNext/Package.swift")
            or path.endswith(".xcconfig") or path.split("/")[-1] == "project.pbxproj")


def source_flags(text: str, blob: str | None = None) -> list[bool]:
    """CI's lexer's source-line flags of TEXT: computed per line for a plain file (MULTILINE_MARKERS), else read from
    the blob's cache entry or lexed and stored there. Any cache error only skips the cache."""
    lexer = swift_lexer()  # loads CI's lexer even for a plain file: one that does not load turns the App rules off
    if not any(marker in text for marker in MULTILINE_MARKERS):
        return [bool(line.strip()) and not line.lstrip().startswith("//") for line in text.split("\n")]
    entry = LEX_CACHE["dir"] / blob if LEX_CACHE["dir"] and blob and re.fullmatch(r"[0-9a-f]{40,64}", blob) else None
    if entry is not None:
        try:
            cached = entry.read_text()
            if len(cached) == text.count("\n") + 1 and set(cached) <= {"0", "1"}:
                return [c == "1" for c in cached]
        except OSError:
            pass
    flags = lexer(text)
    if entry is not None:
        try:
            entry.parent.mkdir(parents=True, exist_ok=True)
            tmp = entry.with_name(entry.name + f".{os.getpid()}.tmp")
            tmp.write_text("".join("1" if f else "0" for f in flags))
            os.replace(tmp, entry)
        except OSError:
            pass
    return flags


@dataclass
class NetHit(Added):
    """A hit of a net-count rule: BUCKET names what grew (`root`, `other`, `total`, `new:<path>`), EXCESS how much
    over LIMIT (the measured amount is EXCESS + LIMIT).

    An additive hit with EXCESS <= 0 is a measurement, not a finding: check() drops it; check_own needs it to take
    what the branch already had off a merge's amount. WARN marks a hit check() reports as a warning, never a refusal
    (the `app-size` growth buckets and app-type's `scan:<path>` for now). ADDITIVE: the amount adds up over pushes
    (lines of growth); a fact that is true or not (`new:<path>`, a new file or type; `scan:<path>`) is not: it is
    always reported, and in a merge it is the push's own only when the other side does not have it.
    check_own compares a merge's ranges by bucket, not by line text: a count has no line to match.
    """
    bucket: str = ""
    excess: int = 0
    warn: bool = False
    limit: int = 0
    additive: bool = True


@dataclass
class SourceLine(Added):
    """An added or removed source line; ORDINAL is its 1-based place among its file version's source lines."""
    ordinal: int = 0


@dataclass
class AppFile:
    """One changed App Swift file: its added and removed source lines, and whether it is new, deleted, a root file."""
    path: str
    is_new: bool
    root: bool
    added: list[SourceLine]
    removed: list[SourceLine]
    is_deleted: bool = False
    head_lines: list[str] = field(default_factory=list)
    base_lines: list[str] = field(default_factory=list)
    head_flags: list[bool] = field(default_factory=list)  # CI's lexer: whether each head line is a source line
    base_flags: list[bool] = field(default_factory=list)  # the same for each base line


def app_rel(path: str) -> str:
    return path[len(APP):]


def is_root_file(path: str) -> bool:
    """A composition-root file: AppDelegate, CmuxNextApp or AppServices(+X).swift directly in the App folder.

    Feature folders' `AppServices+Cloud.swift` and the like are feature code, not wiring.
    """
    rel = app_rel(path)
    return "/" not in rel and ROOT_FILE.match(rel) is not None


def destination(path: str) -> str:
    """Where PATH's code goes: the design doc's destination map, named, not copied (a copy drifts from the doc)."""
    rel = app_rel(path)
    top = rel.split("/", 1)[0] if "/" in rel else ""
    return (f"its domain package (the `{top}` folder's row in {DESIGN}; no row: add one)" if top
            else f"its domain package ({DESIGN})")


def app_file(change: FileChange) -> AppFile:
    """CHANGE's added and removed source lines, each judged on its whole file version by CI's lexer (a line in a
    block comment or a multi-line string is what it is there)."""

    def source(flags: list[bool], changed: list[Added]) -> list[SourceLine]:
        ordinals = list(itertools.accumulate(map(int, flags)))
        return [SourceLine(line.path, line.number, line.text, ordinals[line.number - 1]) for line in changed
                if 0 < line.number <= len(flags) and flags[line.number - 1]]

    if "app_file" not in change.memo:  # app-size and app-type read the same AppFile: lex each file once
        head_blob, base_blob = change.memo.get("blobs") or (None, None)
        head_flags = source_flags("\n".join(change.head_lines), head_blob)
        base_flags = source_flags("\n".join(change.base_lines), base_blob)
        change.memo["app_file"] = AppFile(change.path, change.is_new, is_root_file(change.path),
                                          source(head_flags, change.added), source(base_flags, change.removed),
                                          change.is_deleted, change.head_lines, change.base_lines, head_flags,
                                          base_flags)
    return change.memo["app_file"]


@functools.cache
def string_tokens(hashes: int, multi: bool) -> re.Pattern:
    r"""Inside a string literal opened with HASHES `#` and one or three quotes: an escape (`\` and the same hashes;
    `\(` opens an interpolation) and the closing quotes with the same hashes. A raw string's bare `\` is text."""
    h = "#" * hashes
    return re.compile(r"\\" + h + r"(?:(?P<interp>\()|.)?|" + ('"""' if multi else '"') + h)


@functools.cache
def xregex_tokens(hashes: int) -> re.Pattern:
    """Inside an extended regex literal `#/.../#` with HASHES `#`: an escape, or the closing `/` and hashes."""
    return re.compile(r"\\.|/" + "#" * hashes)


def regex_can_start(line: str, index: int) -> bool:
    """A `/` at INDEX of LINE stands where an expression starts (after an operator, an opener, a comma, a colon,
    a keyword such as `return`, or at the start of the line), so it may open a bare regex, not divide."""
    before = line[:index].rstrip()
    if not before or before[-1] in "([{,:;=!&|?+-*<>%^~":
        return True
    word = re.search(r"\w+$", before)
    return word is not None and word.group() in REGEX_KEYWORDS


class TypeScan(NamedTuple):
    """type_scan's account of a file version: ROWS per line (brace depth at its start, whether it starts in code,
    its code braces in order, its code text: comments left out, string and regex contents blanked), and PROBLEM,
    where the braces do not balance (None when they do)."""
    rows: list[tuple[int, bool, str, str]]
    problem: str | None


def type_scan(lines: list[str]) -> TypeScan:
    """The code braces of LINES: braces in comments (nested block comments too), string literals (one-line,
    multi-line and raw, with their interpolations read as code) and regex literals (`/.../`, `#/.../#`) do not
    count, and a line that starts inside a comment, a multi-line string or a regex is not code.

    A `}` with no opener, a one-line string that does not close on its line, and braces, a comment, a string or a
    regex still open at the end are a PROBLEM: the scan cannot see where types start and end, so app-type warns
    and leaves the file out (never a silent clamp at depth 0).
    """
    rows: list[tuple[int, bool, str, str]] = []
    depth, stack, problem = 0, [], None  # frames: [mode, a string's hashes / a comment's nesting / open parens]
    for number, line in enumerate(lines, 1):
        start, in_code, braces, i, text = depth, not stack, [], 0, []
        while True:
            mode = stack[-1][0] if stack else "code"
            if mode in ("code", "interp"):
                match = (INTERP_TOKENS if mode == "interp" else CODE_TOKENS).search(line, i)
                if match is None:
                    if mode == "code":
                        text.append(line[i:])
                    break
                token = match.group()
                if mode == "code":  # the code text: what the file's own statements say, for TYPE_DECL
                    text.append(line[i:match.start()] + ("" if token == "//" else " " if token == "/*" else
                                                         '"' if match["quote"] else "/" if token == "/" else
                                                         "" if match["xregex"] else token))
                i = match.end()
                if token == "//":
                    break
                if token == "/*":
                    stack.append(["block", 1])
                elif match["quote"]:
                    stack.append(["multi" if match["quote"] == '"""' else "string", len(match["hashes"])])
                elif match["xregex"]:
                    stack.append(["xregex", len(match["xregex"])])
                elif token == "/":
                    regex = BARE_REGEX.match(line, match.start()) if regex_can_start(line, match.start()) else None
                    if regex:
                        i = regex.end()
                        if mode == "code":
                            text.append("/")
                elif token == "{":
                    depth += 1
                    braces.append("{")
                elif token == "}":
                    if depth == 0:
                        problem = problem or f"a `}}` with no opener on line {number}"
                    else:
                        depth -= 1
                        braces.append("}")
                elif token == "(":
                    stack[-1][1] += 1
                elif stack[-1][1] == 0:  # the `)` that closes the interpolation
                    stack.pop()
                else:
                    stack[-1][1] -= 1
            elif mode == "block":
                match = BLOCK_TOKENS.search(line, i)
                if match is None:
                    break
                i = match.end()
                stack[-1][1] += 1 if match.group() == "/*" else -1
                if stack[-1][1] == 0:
                    stack.pop()
            else:
                pattern = (xregex_tokens(stack[-1][1]) if mode == "xregex"
                           else string_tokens(stack[-1][1], mode == "multi"))
                match = pattern.search(line, i)
                if match is None:
                    break
                i = match.end()
                if mode != "xregex" and match["interp"]:
                    stack.append(["interp", 0])
                elif not match.group().startswith("\\"):
                    stack.pop()
                    if not stack:
                        text.append('"' if mode in ("string", "multi") else "/")
        strings = [k for k, frame in enumerate(stack) if frame[0] == "string"]
        if strings:  # a one-line string literal cannot go on to the next line
            problem = problem or f"a string literal that does not close on line {number}"
            del stack[strings[0]:]
        rows.append((start, in_code, "".join(braces), "".join(text)))
    if stack:
        names = {"block": "block comment", "multi": "multi-line string", "xregex": "regex literal",
                 "interp": "string interpolation"}
        problem = problem or f"a {names[stack[-1][0]]} still open at the end"
    elif depth:
        problem = problem or f"{depth} brace(s) still open at the end"
    return TypeScan(rows, problem)


class TypeDecl(NamedTuple):
    """A type declared in a file version (type_decls), at any depth, with 0-based line indexes.

    QUAL is its name qualified by the types, extensions and functions around it (`TextBoxView.Metrics`,
    `AppServices.Big`, `Model.load().Row`); DECL its declaration line, FIRST its first attribute line, END one past
    its closing `}`; PRIVATE marks `private`/`fileprivate`; NESTED that it is inside any brace scope; IN_EXTENSION
    that the scope right around it is an `extension` (such a member is held like a top-level type); PARENTS the
    QUALs of the types around it.
    """
    qual: str
    kind: str
    decl: int
    first: int
    end: int
    private: bool
    nested: bool
    in_extension: bool
    parents: tuple[str, ...]


class ExtensionBlock(NamedTuple):
    """An `extension NAME { ... }` block of a file version (type_decls): FIRST its first attribute line, END one
    past its closing `}` (0-based). Its members belong to the type NAME, so a type declared in the same file is
    judged with them (type_candidates)."""
    name: str
    first: int
    end: int


class Scopes(NamedTuple):
    """type_decls' account of a file version: its TYPES and its EXTENSIONS, each in order."""
    types: list[TypeDecl]
    extensions: list[ExtensionBlock]


def statements(code: str) -> list[str]:
    """The `;`-separated statements of a line's code text (type_scan), stripped: `let a = 1; struct Foo {`
    declares Foo, as `struct Foo {` does."""
    return [part.strip() for part in code.split(";")]


def type_decls(lines: list[str], rows: list[tuple[int, bool, str, str]]) -> Scopes:
    """Every type and extension block declared in LINES (type_scan's ROWS), in order: the brace scope stack names
    each scope a type, an extension or a member (func, init, var) opens, and closes each type and extension at its
    own `}`. A declaration is read from the line's code text, so one after a block comment (`/* x */ struct Foo`)
    or after an earlier statement (`let a = 1; struct Foo`) counts too."""
    found: list[list] = []  # a type's fields, or an extension's [name, first, end] (EXTENSION_ROWS holds which)
    extension_rows: set[int] = set()
    stack: list[tuple[str, str, int | None]] = []  # (kind, label, index in FOUND for a type or an extension)
    pending: tuple[str, str, int | None] | None = None  # the declaration the next `{` opens

    def first_line(j: int, depth: int) -> int:
        first = j
        while first > 0 and rows[first - 1][:2] == (depth, True) and ATTRIBUTE_LINE.match(rows[first - 1][3]):
            first -= 1
        return first

    for j, (depth, in_code, braces, code) in enumerate(rows):
        stored = False
        parts = statements(code) if code.strip() else []
        typed = next(((part, match) for part in parts if (match := TYPE_DECL.match(part)) is not None), None)
        if typed is not None:
            part, match = typed
            labels = [label for _, label, _ in stack if label]
            found.append([".".join(labels + [match["name"]]), match["kind"], j, first_line(j, depth), j + 1,
                          re.search(r"\b(private|fileprivate)\b", part[:match.start("kind")]) is not None,
                          bool(stack), bool(stack) and stack[-1][0] == "extension",
                          tuple(found[index][0] for _, _, index in stack
                                if index is not None and index not in extension_rows)])
            pending = ("type", match["name"], len(found) - 1)
        elif parts and (match := SCOPE_DECL.match(parts[0])) is not None:
            kind, name = match["kind"], match["name"] or match["kind"]
            if kind == "extension":
                extension_rows.add(len(found))
                found.append([name, first_line(j, depth), j + 1])
                pending = ("extension", name, len(found) - 1)
            elif kind in ("func", "init", "deinit", "subscript"):
                pending = ("member", f"{name}()", None)
            elif kind in ("var", "let"):  # a computed property opens its body on its own line, or not at all
                pending, stored = ("member", name, None), True
            else:
                pending = None
        for brace in braces:
            if brace == "{":
                stack.append(pending or ("other", "", None))
                pending = None
            else:
                pending = None
                if stack and (index := stack.pop()[2]) is not None:
                    found[index][-1 if index in extension_rows else 4] = j + 1
        if stored:
            pending = None
    return Scopes([TypeDecl(*entry) for k, entry in enumerate(found) if k not in extension_rows],
                  [ExtensionBlock(*entry) for k, entry in enumerate(found) if k in extension_rows])


def is_generic(key: str) -> bool:
    """KEY (a stripped line) has only braces, punctuation, numbers, attributes and GENERIC_WORDS: alone it proves no
    move. A token scan, linear in the line (a regex with a nested repeat backtracks exponentially on a long number).
    """
    return all(token.isdigit() or token in GENERIC_WORDS or (token[0] == "@" and len(token) > 1)
               or not (token[0].isalnum() or token[0] == "_") for token in TOKEN.findall(key))


class MoveCredit(NamedTuple):
    """credit_moves' account of one file's added lines: MOVED it credited, REST it neither credited nor explained.

    A line BRIDGE names or EXPLAINED took is in neither list. A summary of a file's new lines reads REST (and MOVED
    when moved-in lines are growth), so it comes from the same accounting as the credit and never needs a clamp.
    """
    moved: list[SourceLine]
    rest: list[SourceLine]


def braces(key: str) -> tuple[int, int]:
    """(opening, closing) braces of KEY's code, string contents and a trailing `//` comment left out."""
    code = code_of(key)
    return code.count("{"), code.count("}")


def credit_moves(lines: list[SourceLine], pools: list[collections.Counter], explained: collections.Counter | None = None,
                 bridge: Callable[[str], bool] = lambda key: False) -> MoveCredit:
    """Which of LINES (one file's added source lines, in head order) moved here from POOLS; consumes what it credits.

    A line is moved when its stripped text is in a pool (the first that has it) and it is in a run of at least
    MOVE_RUN source lines in a row that are all in a pool. A run credits each specific line and at most
    MOVE_GENERIC_PER_LINE generic ones (is_generic: `}`, `return nil`) per specific one: those match some removed
    line anywhere, so on their own they prove nothing. A run credits no more closing braces than its credited lines
    open: a `}` with no opener in the run (the `}` of a new `extension` or `Task { ... }` wrapped around a moved
    block) closes code that did not move, so the last such `}` lines are left out. Counting braces over the whole
    run, not line by line, keeps a block whose -U0 hunk starts with the `}` of the block before it (and ends with
    an opener) whole. What a run does not credit goes back to the pools.

    Two kinds of line keep a run going without being in it (neither credited nor counted toward MOVE_RUN), so a
    moved block is judged whole and never cut into pieces by lines that are not part of the move: a line BRIDGE
    names (a new file's imports, which its moved share leaves out), and a line EXPLAINED by the file's own side (a
    Counter of that side's removed lines, consumed). A specific line is taken from EXPLAINED first. A generic line
    goes with the specific line before it: after one EXPLAINED took (a re-indented statement's `}`) it is taken
    from EXPLAINED first, so a file's own re-added braces never join a moved block; otherwise (after a pool line:
    the braces of a moved block; at the start, after a gap or after a new line) it is taken from POOLS first. Either
    way it falls back to the other source.

    Returns the lines it credited (MoveCredit.moved) and the lines that neither a move nor the file's own side
    explains (MoveCredit.rest), both in head order: a line of a run that is not credited goes to EXPLAINED when
    EXPLAINED has it, and to REST only when it does not.
    """
    moved: list[SourceLine] = []
    rest: list[SourceLine] = []
    run: list[tuple[SourceLine, str, int]] = []

    def close() -> None:
        specific = sum(1 for _, key, _ in run if not is_generic(key))
        credited = [False] * len(run)
        if len(run) >= MOVE_RUN and specific > 0:
            generic_left = MOVE_GENERIC_PER_LINE * specific
            for i, (_, key, _) in enumerate(run):
                if not is_generic(key):
                    credited[i] = True
                elif generic_left > 0:
                    credited[i], generic_left = True, generic_left - 1
            unmatched = sum(closing - opening for (_, key, _), ok in zip(run, credited) if ok
                            for opening, closing in [braces(key)])
            for i in reversed(range(len(run))):
                if unmatched <= 0:
                    break
                opening, closing = braces(run[i][1])
                if credited[i] and is_generic(run[i][1]) and closing > opening:
                    credited[i], unmatched = False, unmatched - (closing - opening)
        for (line, key, source), ok in zip(run, credited):
            if ok:
                moved.append(line)
                continue
            pools[source][key] += 1
            if explained is not None and explained[key] > 0:
                explained[key] -= 1
            else:
                rest.append(line)
        run.clear()

    previous = None
    after = None  # where the last specific line came from: "pool", "explained", or None (start, gap, new line)
    for line in lines:
        key = line.text.strip()
        if previous is not None and line.ordinal != previous + 1:
            close()
            after = None
        previous = line.ordinal
        if bridge(key):
            continue
        generic = is_generic(key)
        if explained is not None and explained[key] > 0 and (not generic or after == "explained"):
            explained[key] -= 1
            after = after if generic else "explained"
            continue
        source = next((i for i, pool in enumerate(pools) if pool[key] > 0), None)
        if source is not None:
            pools[source][key] -= 1
            run.append((line, key, source))
            after = after if generic else "pool"
        elif explained is not None and explained[key] > 0:
            explained[key] -= 1
        else:
            close()
            rest.append(line)
            after = after if generic else None
    close()
    return MoveCredit(moved, rest)


def lost_lines(files: list[AppFile], readding: list[AppFile],
               keep: collections.Counter | None = None) -> collections.Counter:
    """The removed source lines of FILES (stripped) that no added line of READDING puts back: what really left.

    A specific line removed and added back with the same stripped text (a re-indented block, a line git's -U0
    diff pairs differently) is still there, so it is not lost and cannot be credited as moved anywhere. A generic
    line is lost whenever it is removed: every edit re-adds braces, and credit_moves credits a generic line only
    in a run that a specific moved line proves, never after a line the file's own side explains, and a `}` only
    when the run opens it. KEEP (stripped lines) are added lines of READDING that do not put a line back: the
    placements being judged (app_type's types), which a move into them must still be able to explain.
    """
    removed = collections.Counter(r.text.strip() for f in files for r in f.removed)
    added = collections.Counter(a.text.strip() for f in readding for a in f.added) - (keep or collections.Counter())
    return collections.Counter({key: count if is_generic(key) else count - added[key]
                                for key, count in removed.items() if is_generic(key) or count > added[key]})


def host_problem(file: AppFile) -> str | None:
    """Why the new FILE is not a Host conformance file of one-line forwards, or None when it is one.

    Its source lines are imports, attributes and `extension AppServices: <Domain>Host {` blocks whose members are
    each one `func`, `subscript`, `typealias` or computed `var` on one line with at most one brace pair
    (`func quit() { quit.run() }`): the forwards a domain's Host protocol needs, never the domain's logic. A member
    that stores state (any `let`, a `var` with `=` or with no body, e.g. `static var cache = [:]`) is refused: a
    stored static in an extension is a singleton by another name, not a forward to a domain object.
    """
    depth, declared = 0, False
    for line in file.added:
        code = code_of(line.text).strip()
        where = f"line {line.number} (`{code[:60]}`)"
        if depth == 0:
            if IMPORT_LINE.match(code) or ATTRIBUTE_LINE.match(code):
                continue
            if not (HOST_DECL.match(code) and code.endswith(("{", "{}"))):
                return f"{where} is outside `extension AppServices: <Domain>Host {{ ... }}`"
            declared, depth = True, (0 if code.endswith("{}") else 1)
        elif code == "}":
            depth = 0
        elif ATTRIBUTE_LINE.match(code):
            continue
        elif (member := HOST_MEMBER.match(code)) is None or ";" in code or not code.count("{") == code.count("}") <= 1:
            return f"{where} is not a one-line forward"
        elif member["kind"] == "let" or (member["kind"] == "var" and ("=" in code.split("{", 1)[0] or "{" not in code)):
            return f"{where} stores state (a `let`, or a `var` with `=` or no body): not a one-line forward"
    if depth:
        return "its extension block does not close"
    return None if declared else "a Host file declares `extension AppServices: <Domain>Host`"


def small_helper(decl: TypeDecl, source: int) -> bool:
    """DECL is a helper that may stay in its file: PRIVATE_TYPE_MAX source lines or fewer (its `extension` blocks
    in the file included, type_extent), and private (at any level) or nested in another type's or a function's
    body (not a member of an `extension`)."""
    return source <= PRIVATE_TYPE_MAX and (decl.private or (decl.nested and not decl.in_extension))


class TypeCandidate(NamedTuple):
    """A type app_type judges: DECL in FILE's head, its SOURCE lines, the added source LINES a move may explain,
    WHOLE when the base held it as a small helper (it is judged over all its lines, not only the added ones),
    EXTENDED when `extension` blocks in the file add to its lines, and OUTER, the judged type it is inside (its
    body, or an `extension` of it): such a type is judged on the outer's credit, which holds its lines already,
    so no removed line is drawn twice. OUTER is None for a type that draws from the pools itself."""
    file: AppFile
    decl: TypeDecl
    source: int
    lines: list[SourceLine]
    whole: bool
    extended: bool
    outer: str | None


def type_extent(decl: TypeDecl, extensions: list[ExtensionBlock]) -> list[range]:
    """DECL's lines in its file (0-based ranges): its own declaration and body, and every `extension` block of it or
    of a type inside it (`extension T`, `extension T.Inner`) in the same file. A small private type whose body is
    in extensions (`private struct V: View { var body: some View { content } }` and `extension V { ... }`) is as
    large as all of them."""
    return [range(decl.first, decl.end)] + [range(e.first, e.end) for e in extensions
                                            if e.name == decl.qual or e.name.startswith(decl.qual + ".")]


def type_candidates(file: AppFile, base: Scopes, head: Scopes) -> list[TypeCandidate]:
    """The types of FILE that must be moves, in head order (BASE and HEAD: type_decls of its two versions; a new
    file has an empty BASE, so each of its types is new).

    A type is new when its qualified name is not in the base and its declaration line is added; a new type that
    is a small helper (small_helper) or carries TYPE_ESCAPE passes, and the declaration line of a type renamed in
    place (a base type of the same kind and outer scope that the head no longer has) is the old declaration, not
    new code. A type the base held as a small helper that is one no more (it lost `private`, or grew past
    PRIVATE_TYPE_MAX) is judged whole: the base never judged it, so judging only the lines a push adds would let a
    helper grow into a major type over a few pushes. A type's size and lines are its type_extent: its `extension`
    blocks in this file count. A type inside a judged type is judged too, on the outer's credit (OUTER); a type
    inside a small helper that passed is part of that helper's PRIVATE_TYPE_MAX lines; a type inside an escaped
    type is judged on its own (the escape names one type, not all it holds).
    """
    def source(flags: list[bool], extent: list[range]) -> int:
        return sum(1 for r in extent for n in r if n < len(flags) and flags[n])

    def parent(decl: TypeDecl) -> str:
        return decl.qual.rpartition(".")[0]

    def inside(decl: TypeDecl, quals: list[str]) -> str | None:
        """The innermost of QUALS that DECL is inside (its body, or an extension of it)."""
        return max((q for q in quals if decl.qual.startswith(q + ".")), key=len, default=None)

    old_types: dict[str, TypeDecl] = {}
    for decl in base.types:
        old_types.setdefault(decl.qual, decl)
    head_names = {decl.qual for decl in head.types}
    gone = collections.Counter((d.kind, parent(d)) for d in base.types if d.qual not in head_names)
    added = {a.number: a for a in file.added}
    judged: list[str] = []
    helpers: list[str] = []  # small helpers that passed: what they hold is in their PRIVATE_TYPE_MAX lines
    out: list[TypeCandidate] = []
    for decl in head.types:
        outer = inside(decl, judged)
        helper = inside(decl, helpers)
        if helper is not None and (outer is None or len(helper) > len(outer)):
            continue
        extent = type_extent(decl, head.extensions)
        size = source(file.head_flags, extent)
        mine = sorted((added[n + 1] for r in extent for n in r if n + 1 in added), key=lambda line: line.number)
        small = small_helper(decl, size)
        exempt = small or escaped(file.head_lines, decl.decl, TYPE_ALLOW)
        old = old_types.get(decl.qual)
        if old is None:
            if decl.decl + 1 not in added:  # a scope around it was renamed: not a new declaration
                continue
            if exempt:
                if small:
                    helpers.append(decl.qual)
                continue
            if gone[(decl.kind, parent(decl))] > 0:
                gone[(decl.kind, parent(decl))] -= 1
                mine = [a for a in mine if a.number != decl.decl + 1]
            out.append(TypeCandidate(file, decl, size, mine, False, len(extent) > 1, outer))
            judged.append(decl.qual)
        elif not exempt and small_helper(old, source(file.base_flags, type_extent(old, base.extensions))):
            out.append(TypeCandidate(file, decl, size, mine, True, len(extent) > 1, outer))
            judged.append(decl.qual)
        elif small:
            helpers.append(decl.qual)
    return out


def may_add_type(file: AppFile) -> bool:
    """FILE's push can add a type app_type refuses: an added line declares a type (TYPE_DECL_ANYWHERE: after a block
    comment or a `;` too), or the base has a type that may be a small helper (HELPER_TYPE) a push can grow without
    touching its declaration (in its body or in an `extension` of it). A cheap test (a regex over the added lines
    and one over the base), so the full scan runs only on such files: a wide rename touches hundreds of files that
    add no type."""
    return (any(TYPE_DECL_ANYWHERE.search(a.text) for a in file.added)
            or HELPER_TYPE.search("\n".join(file.base_lines)) is not None)


def app_type(changes: list[FileChange], moved: collections.Counter) -> list[Added]:
    """The types App files gain that are new code (NetHit per type, bucket `new:<path>:<type>`).

    Judged per type (type_candidates): a type passes when at least MOVE_SHARE of its source lines are moved in
    (credit_moves, the run rule of a new file) or are unchanged lines; a WHOLE candidate passes only when MOVE_SHARE
    of all its lines are moved in. Existing files' types and the types of each new file that new_file_pass passed
    as a move (a split, or a git mv that `git diff --no-renames` shows as a delete and an add, with edits) are
    judged: a type added to a moved file is new code as much as one appended to an existing file. A moved file's
    types are judged on the lines new_file_pass credited there. One pool per push serves every placement in a
    fixed order: the new files (new_file_pass) take first, then the types in path and head order, so one removed
    block is credited to one new file or type only. The pools are move_pools, the computation new_file_pass uses,
    with the drawing types' own lines left out of what puts lines back (KEEP), so that a type moved between two
    existing files, or a nested type lifted in place, still counts, while a generic line removed is always lost
    (other files re-add braces too) and a specific line the other side adds back is subtracted. A root file takes
    from the root's lines first, then the rest's: a type moved into the root is the root budget's to judge
    (app-size). A file whose braces type_scan cannot follow is left out with a warning (fail open, NetHit.warn).
    MOVED is not used.
    """
    app = app_files(changes)
    if not app:
        return []
    placed = new_file_pass(app)
    hits: list[Added] = []
    candidates: list[TypeCandidate] = []
    for file in app:
        # A rename adds no line; a new file that is not a move is app-size's refusal (the Host file holds no type).
        if file.is_deleted or (file.is_new and file.path not in placed.moves) or not may_add_type(file):
            continue
        versions = {"head": file.head_lines} if file.is_new else {"base": file.base_lines, "head": file.head_lines}
        scans = {side: type_scan(lines) for side, lines in versions.items()}
        problem = next((f"{side}: {scan.problem}" for side, scan in scans.items() if scan.problem), None)
        if problem is not None:
            hits.append(NetHit(file.path, 1, f"could not follow this file's braces ({problem}), so its new types "
                               "were not checked (fail open); tell the Performance Lead (PL-guardrails) with this "
                               "line", f"scan:{file.path}", 0, warn=True, additive=False))
            continue
        base = Scopes([], []) if file.is_new else type_decls(file.base_lines, scans["base"].rows)
        candidates += type_candidates(file, base, type_decls(file.head_lines, scans["head"].rows))
    if not candidates:
        return hits

    drawing = [c for c in candidates if c.outer is None and not c.file.is_new]
    keep = {side: collections.Counter(line.text.strip() for c in drawing if c.file.root == side for line in c.lines)
            for side in (True, False)}
    pools = move_pools(app, keep)
    lost = {side: pools[side] - placed.taken[side] for side in (True, False)}
    credited: dict[tuple[str, str], set[int]] = {}
    for c in candidates:
        decl = c.decl
        if c.file.is_new:
            got = placed.moves[c.file.path]
        elif c.outer is not None:
            got = credited[(c.file.path, c.outer)]
        else:
            got = {line.number for line in credit_moves(c.lines, [lost[True], lost[False]] if c.file.root
                                                        else [lost[False], lost[True]]).moved}
        credited[(c.file.path, decl.qual)] = got
        moved_lines = sum(1 for line in c.lines if line.number in got)
        fresh = (c.source if c.whole else len(c.lines)) - moved_lines
        if c.source - fresh >= MOVE_SHARE * c.source:
            continue
        lines = f"{c.source} source lines" + (" with its `extension` blocks in this file" if c.extended else "")
        if c.whole:
            own_file = "its own file" + (" (make it internal)" if decl.private else "") + (
                f" (as an `extension {decl.qual.rpartition('.')[0]}` member)" if decl.nested else "")
            text = (f"type {decl.qual} in an existing App file is no longer a small private or nested helper, "
                    f"{lines} ({fresh} not moved): put it in {destination(c.file.path)}, or move it to {own_file} "
                    "if it must stay in the App (one major type per file, nested types too, CLAUDE.md; only the "
                    f"lines it had before this push count as moved there). Reviewed escape: `{TYPE_ESCAPE}`")
        else:
            where = "a new App file that is a move" if c.file.is_new else "an existing App file"
            text = (f"new type {decl.qual} in {where}, {lines} ({fresh} not moved): put it in "
                    f"{destination(c.file.path)}; a new App file for new code is refused too (app-size); keep it "
                    f"a private helper of <= {PRIVATE_TYPE_MAX} source lines, or use the reviewed escape "
                    f"`{TYPE_ESCAPE}`")
        hits.append(NetHit(c.file.path, decl.first + 1, text, f"new:{c.file.path}:{decl.qual}", c.source,
                           additive=False))
    return hits


def app_files(changes: list[FileChange]) -> list[AppFile]:
    """The App Swift files of CHANGES, each lexed once per push (app_file's memo), in CHANGES' (path) order."""
    return [app_file(c) for c in changes if c.path.startswith(APP) and c.path.endswith(".swift")]


@dataclass
class NewFiles:
    """new_file_pass's result: its refusals, its renames (new file -> the deleted file it renames), the push's one
    Host file, TAKEN, the lines the renames and moves took from each side's pool (root: True), and MOVES, each new
    file it passed as a move (a split, a git mv with edits) -> the head line numbers credit_moves credited there
    (app_type judges each type of such a file on them)."""
    hits: list[Added]
    twins: dict[str, AppFile]
    host: AppFile | None
    taken: dict[bool, collections.Counter]
    moves: dict[str, set[int]] = field(default_factory=dict)


def move_pools(app: list[AppFile], keep: dict[bool, collections.Counter] | None = None
               ) -> dict[bool, collections.Counter]:
    """What a placement (a new file, a new type) may be credited from, per side (root: True): the lines no existing
    App file puts back (lost_lines; a block re-indented in its file and pasted into a new one is new code; a block
    moved into an existing file is not also in a new one). An existing file's re-added specific line is taken from
    its own side's removed lines first, then from the other side's, once (spill). The new files' own lines do not
    cancel their source; KEEP (per side) are the lines of the placements app_type judges, which do not cancel it
    either. The one pool computation of both rules (new_file_pass with no KEEP, app_type with its types' lines),
    so a generic line and a cross-side re-add are counted the same way for a new file and for a type."""
    keep = keep or {True: collections.Counter(), False: collections.Counter()}
    files = {side: [f for f in app if f.root == side] for side in (True, False)}
    existing = {side: [f for f in files[side] if not f.is_new] for side in (True, False)}

    def spill(side: bool) -> collections.Counter:
        """Specific lines SIDE's existing files add back that SIDE did not remove (its KEEP left out)."""
        added = collections.Counter(key for f in existing[side] for a in f.added
                                    if not is_generic(key := a.text.strip())) - keep[side]
        return added - collections.Counter(r.text.strip() for f in files[side] for r in f.removed)

    return {side: lost_lines(files[side], existing[side], keep[side]) - spill(not side) for side in (True, False)}


def new_file_pass(app: list[AppFile]) -> NewFiles:
    """Which new App files of the push (APP, app_files) are renames, moves, its one Host file, or refused new code."""
    hits: list[Added] = []
    pools = move_pools(app)
    root_pool, other_pool = pools[True], pools[False]
    start = {True: root_pool.copy(), False: other_pool.copy()}
    host: AppFile | None = None

    def keys(lines: list[SourceLine]) -> list[str]:
        return [line.text.strip() for line in lines]

    def is_import(key: str) -> bool:
        return IMPORT_LINE.match(key) is not None

    def still_lost(lines: list[SourceLine], pool: collections.Counter) -> bool:
        """Every specific line of LINES is still in POOL: no existing App file put it back, no new file took it."""
        return not collections.Counter(key for key in keys(lines) if not is_generic(key)) - pool

    new_files = [f for f in app if f.is_new]
    twins: dict[str, AppFile] = {}  # a new file that is a rename -> the deleted file it renames
    # A file the push deletes whole and adds back elsewhere, line for line, is a rename however short (no run of a
    # short file reaches MOVE_RUN), when its lines really left: the same lost-lines pool every move draws from, so
    # a deleted file pasted into an existing file is not also renamed. A new root file is split from the root: code
    # from elsewhere does not become wiring by moving, so its twin must be a root file too. Renames are found before
    # any credit_moves, so an exact copy is the rename and a near copy of the same file is not, whatever their names.
    for file in new_files:
        twin = next((d for d in app if d.is_deleted and d not in twins.values() and (d.root or not file.root)
                     and keys(d.removed) == keys(file.added)
                     and still_lost(d.removed, root_pool if d.root else other_pool)), None)
        if twin is not None:
            pool = root_pool if twin.root else other_pool
            for key in keys(file.added):  # what the rename took, no other new file takes
                pool[key] -= 1 if pool[key] > 0 else 0
            twins[file.path] = twin
    moves: dict[str, set[int]] = {}
    for file in new_files:
        if file.path in twins:
            continue
        # The moved share is of non-import source lines on both sides: imports count neither as moved nor as code.
        credited = credit_moves(file.added, [root_pool] if file.root else [other_pool, root_pool],
                                bridge=is_import).moved
        moved_lines = len(credited)
        code = sum(1 for a in file.added if not is_import(a.text.strip()))
        if moved_lines and moved_lines >= MOVE_SHARE * code:
            moves[file.path] = {line.number for line in credited}
            continue
        lines = len(file.added)
        if not (HOST_FILE.match(app_rel(file.path)) and file.root):
            why = ("only a move or the push's one Host conformance file may be added" if not file.root
                   else "a new root file is split from the root files or is a Host conformance")
        elif lines > HOST_FILE_MAX:
            why = f"a Host conformance file has at most {HOST_FILE_MAX} source lines"
        elif (problem := host_problem(file)) is not None:
            why = f"a Host conformance file holds only one-line forwards: {problem}"
        elif host is not None:
            why = f"one new Host conformance file per push ({app_rel(host.path)} is this push's)"
        else:
            host = file
            continue
        number = file.added[0].number if file.added else 1
        hits.append(NetHit(file.path, number, f"new App file, {lines} source lines ({lines - moved_lines} not "
                           f"moved), goes to {destination(file.path)}: {why}", f"new:{file.path}", lines,
                           additive=False))
    return NewFiles(hits, twins, host, {True: start[True] - root_pool, False: start[False] - other_pool}, moves)


def app_size(changes: list[FileChange], moved: collections.Counter) -> list[Added]:
    """The App growth a push may not add or is warned about (NetHit per bucket); see the `app-size` rule's text.

    Per push, in source lines: the root adds at most ROOT_BUDGET lines besides the push's one Host conformance
    file, lines moved into it from feature files included; a new file is refused unless it is a move or that Host
    file (new_file_pass; a new type in an existing App file is app_type's rule). Growth of the
    App as a whole (exactly check-app-size.sh --base's count: a split file's new import lines are growth there
    and here) and of the App outside the root are NetHit.warn hits: warnings, not refusals. Lines moved between
    feature files (a git mv, a split) and out of the root into another App file are not growth (and the latter is
    no root shrink); code moved into the root (a Host file too) counts against the root's budget and gives the
    rest no shrink credit. Code moved into the App from a package is new App code (the rule moves code out of
    the App, never in): it makes no new file or type a move and is App growth. MOVED is not used.
    """
    app = app_files(changes)
    if not app:
        return []
    placed = new_file_pass(app)
    hits, twins, host = list(placed.hits), placed.twins, placed.host
    root_files = [f for f in app if f.root]
    other_files = [f for f in app if not f.root]

    def removed(files: list[AppFile]) -> collections.Counter:
        return collections.Counter(r.text.strip() for f in files for r in f.removed)

    # The Host file is a root file here: what it takes from feature files is moved into the root, not a shrink.
    # A move across the root's edge is found on each file's whole added list, from the lines the other side
    # really lost: a line the file's own side explains (a removed stub's `}`) never cuts a moved block apart, so
    # every line moved out of the root is counted and none becomes free root budget.
    # The renames new_file_pass found are the one rename decision: a rename moves its whole file, so neither of its two
    # files is credited again or lends lines to another move, and a root file renamed into a feature folder (the
    # only rename across the edge: a new root file's twin is a root file) counts all its lines as moved out.
    paired = set(twins) | {twin.path for twin in twins.values()}
    moving_root = [f for f in root_files if f.path not in paired]
    moving_other = [f for f in other_files if f.path not in paired]
    root_lost, other_lost = lost_lines(moving_root, moving_root), lost_lines(moving_other, moving_other)
    root_own, other_own = removed(moving_root), removed(moving_other)
    credit = {f.path: credit_moves(f.added, [other_lost], root_own) for f in moving_root}
    credit.update({f.path: credit_moves(f.added, [root_lost], other_own) for f in moving_other})
    into_root = sum(len(credit[f.path].moved) for f in moving_root)
    out_of_root = sum(len(credit[f.path].moved) for f in moving_other) + sum(
        len(f.added) for f in other_files if f.path in twins and twins[f.path].root)
    # What the summary calls a file's new lines, from the credit's own accounting: the lines its own side does not
    # explain, less (for a feature file) the lines moved out of the root. A root file's moved-in lines are root
    # growth (wiring budget), so they stay in, in head order. A rename has no new lines.
    new_lines = {f.path: [] if f.path in paired else (
        sorted(credit[f.path].moved + credit[f.path].rest, key=lambda line: line.ordinal) if f.root
        else credit[f.path].rest) for f in app}
    fresh = {path: len(lines) for path, lines in new_lines.items()}

    def net(files: list[AppFile]) -> int:
        return sum(len(f.added) - len(f.removed) for f in files)

    def net_bytes(files: list[AppFile]) -> int:
        """UTF-8 bytes of FILES' added source lines minus their removed ones, each with its newline."""
        return sum(len(line.text.encode()) + 1 for f in files for line in f.added) - sum(
            len(line.text.encode()) + 1 for f in files for line in f.removed)

    def top(files: list[AppFile]) -> tuple[str, int, str]:
        """(path, line, summary) of the files with the most added lines no move out of the root explains."""
        grown = sorted(files, key=lambda f: (-fresh[f.path], f.path))
        shown = ", ".join(f"{app_rel(f.path)} +{fresh[f.path]} {'added' if f.root else 'new'}" for f in grown[:3]
                          if fresh[f.path] > 0)
        first = grown[0]
        lines = new_lines[first.path] or first.added
        return first.path, lines[0].number if lines else 1, shown

    # Code moved into the root counts against its wiring budget (a move does not make feature logic wiring). Code
    # moved out of it into another App file is neutral: no root shrink (so it makes no room for new wiring) and no
    # root or feature growth (a pure split of a god file passes, CLAUDE.md "File organization"). A move out of the
    # root into a package is a real root shrink. The push's one Host file (one-line forwards only, host_problem)
    # is outside the budget; what it takes from feature files still gives them no credit.
    root_net = net(root_files) + out_of_root
    other_net = net(other_files) + into_root - out_of_root
    wiring = root_net - (len(host.added) if host else 0)
    total = net(app)
    # Every root change is measured (a hit with excess <= 0 is not a finding; check() drops it): a merge's own
    # root growth is its amount less what the branch's last push already had (check_own).
    if root_files and wiring:
        path, number, shown = top([f for f in root_files if f is not host] or root_files)
        besides = f" besides {app_rel(host.path)}'s {len(host.added)}" if host else ""
        out = (f"; {out_of_root} lines moved from the root into other App files give no root shrink: a move into "
               "a package does" if out_of_root else "")
        hits.append(NetHit(path, number, f"the composition root grows {wiring:+d} source lines{besides}, over its "
                           f"wiring budget of +{ROOT_BUDGET} per push ({shown}{out})", "root", wiring - ROOT_BUDGET,
                           limit=ROOT_BUDGET))
    # Growth warnings, not refusals, until the large domains are out of the App (see the values' comment above).
    if other_files and other_net:
        path, number, shown = top(other_files)
        hits.append(NetHit(path, number, f"App outside the root grows {other_net:+d} source lines "
                           f"({net_bytes(other_files):+d} bytes); move the code to {destination(path)} ({shown})",
                           "other", other_net, warn=True))
    if total:
        path, number, shown = top(app)
        hits.append(NetHit(path, number, f"CmuxNextApp grows {total:+d} source lines ({net_bytes(app):+d} bytes, as "
                           f"check-app-size.sh --base counts lines): pay for it by moving as many App lines to "
                           f"{destination(path)} ({shown})", "total", total, warn=True))
    return hits


# The generic main-actor class deinit crash (swift_scope.py has the evidence): swift-frontend 6.3.3 crashes in -O
# on the isolated deinit of a main-actor class generic by itself or by context. swift_scope.judge is the one
# detector check-concurrency.sh's CI crash-class rule uses too; this rule applies it to what a push adds in Sources
# and Tests, and only a `nonisolated deinit` is the fix.
CLASS_DECL = swift_scope.CLASS_DECL
GENERIC_CLASS_ALLOW = swift_scope.GENERIC_CLASS_ALLOW
GENERIC_TYPE = swift_scope.GENERIC_TYPE
PACKAGE_ROOT = "Packages/macOS/CmuxNext/"
MANIFEST = PACKAGE_ROOT + "Package.swift"


class GenericTypes:
    """Which type names are declared generic (`struct Name<...>`) at one revision.

    KNOWN holds the declarations in the push's own files at that revision. A name it lacks is looked up once in
    the revision's `Name.swift` files (CLAUDE.md: one major type per file, named after the type); a type declared
    in a file of another name is not found, and its extensions read as non-generic (fail open).
    """

    def __init__(self, repo: Path | None, rev: str | None, texts: list[str]):
        self.repo, self.rev = repo, rev
        self.known = {name for text in texts if "<" in text for name in GENERIC_TYPE.findall(text)}
        self.looked: dict[str, bool] = {}
        self.tree: list[str] | None = None

    def __contains__(self, name: str) -> bool:
        if name in self.known:
            return True
        if name not in self.looked:
            self.looked[name] = self.declared_generic(name)
        return self.looked[name]

    def declared_generic(self, name: str) -> bool:
        if self.repo is None or self.rev is None:
            return False
        if self.tree is None:
            self.tree = git(self.repo, "ls-tree", "-r", "--name-only", self.rev, "--", SOURCES, TESTS,
                            check=False).split("\n")
        paths = [p for p in self.tree if p.rsplit("/", 1)[-1] == f"{name}.swift"]
        declared = re.compile(r"\b(?:class|struct|enum|actor)\s+" + re.escape(name) + r"\s*<")
        return any(declared.search(text) for text in blobs(self.repo, [(self.rev, p) for p in paths]).values())


def main_by_default(path: str, targets: list) -> bool:
    """Whether PATH's target is main actor by default, from TARGETS (swift_scope.package_targets of the
    revision's Package.swift: the target whose folder holds PATH). A file in no target's folder (or no
    manifest) counts as main actor."""
    if not path.startswith(PACKAGE_ROOT):
        return True
    main = swift_scope.default_isolation(path[len(PACKAGE_ROOT):], targets)
    return True if main is None else main


@dataclass
class Attributed(Added):
    """A hit in a file the push did not change: CAUSE names the push's change that makes it debt there."""
    cause: str = ""


def generic_signature_context(repo: Path, head: str, changes: dict[str, FileChange],
                              head_types: GenericTypes, base_types: GenericTypes) -> tuple[list[FileChange], dict[str, str]]:
    """(unchanged files the generic-class rule must judge, {path: cause}) for the push's generic-signature changes.

    A push that adds or removes a type's generic parameters (`struct Ledger {` -> `struct Ledger<Entry> {`) makes
    or unmakes every class in an extension of that type generic by context, also in files the push does not
    change. Each `extension` line of such a type is marked touched on both sides (Version.touched): in the
    push's own files, and in every Sources and Tests file at HEAD that extends the type, which is added here
    unchanged (its base text is its head text). The rule then judges those classes against the base, so the
    push owns the candidates it makes and a class that was already debt pairs with itself. A type whose
    parameters only change (`Ledger<Entry>` -> `Ledger<Entry, Key>`) stays generic and marks nothing.
    """
    flipped: dict[str, str] = {}  # type name -> "path:line" of the declaration whose generic signature changed
    for path, change in sorted(changes.items()):
        if not path.endswith(".swift"):
            continue
        head_decls = swift_scope.generic_declarations("\n".join(change.head_lines))
        base_decls = swift_scope.generic_declarations("\n".join(change.base_lines))
        for name in sorted(set(head_decls) ^ set(base_decls)):
            if (name in head_types) != (name in base_types):
                flipped.setdefault(name, f"{path}:{(head_decls.get(name) or base_decls[name])[0]}")
    if not flipped:
        return [], {}
    names = frozenset(flipped)

    def anchors(lines: list[str]) -> dict[int, set[str]]:
        found = {}
        for number, line in enumerate(lines, 1):
            if "extension" in line and (extended := swift_scope.extended_names(line, names)):
                found[number] = extended
        return found

    for path, change in changes.items():
        if path.endswith(".swift"):
            change.head_anchors.update(anchors(change.head_lines))
            change.base_anchors.update(anchors(change.base_lines))
    pattern = (r"extension[[:space:]]+([A-Za-z_][A-Za-z0-9_]*\.)*(" + "|".join(sorted(names))
               + r")([^A-Za-z0-9_]|$)")
    listed = git(repo, "grep", "-l", "-E", pattern, head, "--", SWIFT_SOURCES, SWIFT_TESTS, check=False)
    others = sorted({line.split(":", 1)[1] for line in listed.splitlines() if ":" in line} - set(changes))
    texts = blobs(repo, [(head, p) for p in others])
    added, causes = [], {}
    for path in others:
        if (head, path) not in texts:
            continue
        lines = texts[(head, path)].split("\n")
        marks = anchors(lines)
        if not marks:
            continue
        added.append(FileChange(path, lines, base_lines=lines, head_anchors=set(marks), base_anchors=set(marks)))
        extended = sorted(set().union(*marks.values()))
        causes[path] = "generic by context: it extends " + ", ".join(
            f"`{name}`, whose generic signature this push changes at {flipped[name]}" for name in extended)
    return added, causes


def implicit_deinit(version: Version, index: int) -> tuple[bool, list[int]]:
    """swift_scope.judge for a class declared here. Its context is the generic declarations around it and every
    line of its own body, so a push that only edits or deletes its deinit (or any member) judges it."""
    memo = version.memo
    if "main" not in memo:
        memo["main"] = swift_scope.main_lines(version.lines, version.main_default)
        memo["generic"] = swift_scope.generic_names("\n".join(version.lines))
    local, types = memo["generic"], version.types

    def is_generic(name: str) -> bool:
        return name in local or (types is not None and name in types)

    judged = swift_scope.judge(version.lines, index, is_generic, memo["main"], version.main_default)
    if judged is None:
        return False, []
    first, last = judged.span
    return True, judged.context + list(range(first, last + 1))


row_store = matcher_rule(Matcher(ROW_STORE, ROW_ALLOW, in_row))


def ratchet_code(line: str) -> str:
    """LINE as crash_ratchet.py reads it: a comment line is no code, else swift_code()."""
    return "" if line.lstrip().startswith("//") else ratchet.swift_code(line)


# crash_ratchet.py's `unchecked` class, judged per added line. The ratchet itself counts per module against
# its full-tree baseline, which the pre-push trees (only the changed files) never reach, so before a push only
# this rule sees a new one. A class the ratchet bans (per file, crash-allowlist.json) it refuses itself.
UNCHECKED = Matcher(ratchet.SWIFT["unchecked"], ratchet.ALLOW, code=ratchet_code, window=ratchet.allow_lines)


def unchecked_sendable(changes: list[FileChange], moved: collections.Counter) -> list[Added]:
    banned_everywhere = "unchecked" in ratchet.banned_kinds("swift")
    banned_modules = {module for kind, module in ratchet.banned_in("swift") if kind == "unchecked"}
    judged = [c for c in changes if not banned_everywhere and module_of(c.path) not in banned_modules]
    return matcher_rule(UNCHECKED)(judged, moved)


def module_of(path: str) -> str:
    """The Swift module of a path under Sources/ (its first folder there)."""
    return path[len(SOURCES):].split("/", 1)[0] if path.startswith(SOURCES) else ""


# ---- task-priority (PL-qos)
# Every off-main task and queue states its priority on purpose (Lawrence's threading items 3 and 5,
# plans/cmux-next/PATTERNS.md P14): a detached Task names `priority:`, a global queue its `qos:`, a new serial
# queue its `qos:` or its `target:`. A plain `Task { }` is not counted: it inherits its caller's priority and actor,
# which is right in almost every case (lead, 2026-10-24). The argument list is read to its closing parenthesis, so a
# call split over lines counts by what it names.
TASK_CALL = re.compile(r"\bTask\.detached\s*[({]|\bDispatchQueue\.global\(|\bDispatchQueue\(\s*label:")
STATED = re.compile(r"\b(priority|qos|target):")
RESERVED_LEVEL = re.compile(r"\b(priority|qos):\s*(\.|\w+\.)?(userInteractive|unspecified|background)\b")
QOS_ALLOW = "qos-allow:"
TASK_ARGS_MAX_LINES = 8  # an argument list longer than this is not a queue or task init in this codebase


def unstated_priority(version: Version, index: int) -> tuple[bool, list[int]]:
    """Whether the detached Task or queue call on line INDEX names no priority, QoS or target, or names a level the
    model keeps for other work: `.userInteractive` (the main thread and the threads a frame waits for only),
    `.unspecified` (unstated in effect) or `.background` (work nothing ever waits for: say so in the escape)."""
    code = code_of(version.lines[index])
    match = TASK_CALL.search(code)
    if match is None:
        return False, []
    rest = code[min(i for i in (code.find("(", match.start()), code.find("{", match.start())) if i >= 0):]
    if rest.startswith("{"):
        return True, []
    args, depth = "", 0
    lines = [rest] + [code_of(line) for line in version.lines[index + 1:index + TASK_ARGS_MAX_LINES]]
    for line in lines:
        for i, c in enumerate(line):
            depth += c == "("
            depth -= c == ")"
            if depth == 0:
                args += line[:i + 1]
                return not STATED.search(args) or bool(RESERVED_LEVEL.search(args)), []
        args += line + "\n"
    return not STATED.search(args) or bool(RESERVED_LEVEL.search(args)), []


# ---- raw-observation (TERMINAL CREATE COST, lead 2026-11-05)
# A local change costs O(changed items), never O(session) (CLAUDE.md "Go past Chrome", PATTERNS.md P3). A test proves
# it by counting the observation trackings one change wakes (CmuxNextCompat `ObservationWakes`); it sees only the
# three tracked wrappers, so an observer written on a raw `withObservationTracking` is invisible to it. New code
# observes through a wrapper; the wrappers themselves are the only raw callers.
RAW_OBSERVATION = re.compile(r"\bwithObservationTracking\b")
OBSERVATION_WRAPPERS = frozenset({
    SOURCES + "CmuxNextCompat/ObservationStream.swift",
    SOURCES + "CmuxNextCompat/SingleArmedTracking.swift",
    SOURCES + "CmuxNextBrowser/UI/ObservationLoop.swift",
})


def outside_observation_wrappers(version: Version, index: int) -> tuple[bool, list[int]]:
    """Whether VERSION is not one of the tracked observation wrappers (their own raw call is the point)."""
    return version.path not in OBSERVATION_WRAPPERS, []


# ---- observation-onchange / observation-scope (plans/cmux-next/main-thread-scheduling.md G2 and 1.4, MTS step 2)
# A `withObservationTracking` will-set callback runs synchronously inside the write that fired it (the store drain):
# an `onChange:` only marks dirty and enqueues; it never reads the model or computes (G2). An observation closure
# (an `ObservationStream`, `ObservationLoop` or tracking apply closure) re-runs on any change to anything it read, so
# a walk over every workspace or tab in it makes every change cost O(session) on main (the 03:03Z loop, O1-O9): it
# reads one item, or the list an `ObservedItems` owner keeps (the list and the ids, no item field). Both rules are a
# lexical early warning on what a push adds; the runtime record (G3, `ObservationWakes`) checks the effect.
# The text is read as one string of code (comments dropped, string contents blanked), so a closure or a chain may span
# lines; a hit is reported on the line of its `onChange:`, its `for` or its collection name.
OBSERVATION_OPENER = re.compile(r"\b(?:ObservationStream(?:\s*\.\s*current)?|ObservationLoop|withObservationTracking)"
                                r"\s*(?:\(\s*)?\{|\.track\s*\(\s*shape\s*:")
OBSERVATION_ONCHANGE = re.compile(r"\bonChange\s*:\s*\{")
ONCHANGE_LINE = re.compile(r"\bonChange\s*:")
ONCHANGE_ALLOW = re.compile(r"//\s*onchange-allow:\s*\S")
SCOPE_ALLOW = re.compile(r"//\s*observation-scope-allow:\s*\S")
# The session-wide collections (1.4): every workspace, every tab, the screens of the windows, a store map's values.
# `tabs` and `screens` are one item's own list when their receiver chain names one item (`workspace.screens`,
# `pane.tabs`, `$0.tabs`): a per-workspace observation is the pattern, not the debt (section 3).
SESSION_NAME = r"(?:\b(?:workspaces|allWorkspaces|tabs|allTabs|liveTabs|screens)\b(?:\s*\(\s*\))?\s*[?!]?|\.values\b)"
SESSION_COLLECTION = re.compile(SESSION_NAME)
ITEM_LISTS = frozenset({"tabs", "screens"})
ONE_ITEM = re.compile(r"(?i)(?:workspace|pane|screen|window|tab|group|listed|item)$|^\$\d+$")
WALK = (r"(?:\s*\.\s*(?:lazy|values|reversed\s*\(\s*\))\b)*\s*\.\s*(?P<walk>map|flatMap|compactMap|filter|forEach|reduce|"
        r"contains|allSatisfy|sorted|min|max|enumerated|joined|first\s*\(\s*where|last\s*\(\s*where|count\s*\(\s*where"
        r"|first\s*\{|last\s*\{)")
SESSION_WALK = re.compile(SESSION_NAME + WALK)
SESSION_FOR = re.compile(r"\bfor\b(?:\s+case)?[^{;]*?\bin\b(?P<seq>[^{;]*)\{")
# A walk down from a collection into the collections of each item (`.flatMap(\.panes)`, `.map(\.tabs)`).
NESTED_WALK = re.compile(r"\.\s*(?:map|flatMap|compactMap)\s*\(\s*\\\s*\.\s*(?:screens|panes|tabs)\b")
SCOPE_LINE = re.compile(SESSION_NAME + r"|\bfor\b|\\\s*\.\s*(?:screens|panes|tabs)\b")
# What an `ObservedItems` owner may read of its list: the ids (a `let`, untracked), never a field.
IDS_ONLY = re.compile(r"\s*(?:\(\s*\\\s*\.\s*id\s*\)|\{\s*\$0\s*\.\s*id\s*\}|\(\s*ObjectIdentifier(?:\s*\.\s*init)?\s*\)"
                      r"|\{\s*ObjectIdentifier\s*\(\s*\$0\s*\)\s*\})")
CLOSURE_HEAD = re.compile(r"^\s*(?:@\w+\s+)*(?:\[[^\]]*\]\s*)?(?:\([^)]*\)|_|\w+(?:\s*,\s*\w+)*)?\s*\bin\b")
# A closure handed to one of these runs after the write, so what it does is not the onChange's own work.
DEFERRING = frozenset({"Task", "detached", "run", "enqueue", "schedule", "async", "asyncAfter", "perform", "post",
                       "yield", "after"})
CONTROL = re.compile(r"\b(?:if|guard|for|while|switch|let|var|do|repeat|return|defer|try|await)\b")
COMPUTES = re.compile(r"\.\s*(?:map|flatMap|compactMap|filter|forEach|reduce|contains|allSatisfy|sorted|min|max|first|"
                      r"last|joined|count)\b|\b(?:for|while|if|guard|switch)\b")
DIRTY_MARK = re.compile(r"^[\w.?!]+\s*=\s*(?:true|false|nil|\d+)$")
SELF_GUARD = re.compile(r"^guard\s+let\s+self(?:\s*=\s*self)?\s+else\s*\{\s*return\s*\}$")


class ObservationText(NamedTuple):
    """One file's code as a single string (comments dropped, string contents blanked) with each line's start."""
    code: str
    starts: list[int]

    def line(self, pos: int) -> int:
        """The 0-based line of POS."""
        return bisect.bisect_right(self.starts, pos) - 1


_BRACKET_RE = re.compile(r"[{}()\[\]]")


def _version_raw(version: Version) -> str:
    if version.raw_text is not None:
        return version.raw_text
    raw = version.memo.get("_raw_text")
    if raw is None:
        raw = version.memo["_raw_text"] = "\n".join(version.lines)
    return raw


def version_code_lines(version: Version) -> list[str]:
    codes = version.memo.get("code-lines")
    if codes is None:
        codes = version.memo["code-lines"] = [code_of(line) for line in version.lines]
    return codes


def observation_text(version: Version) -> ObservationText:
    memo = version.memo.get("observation-text")
    if memo is None:
        codes = version_code_lines(version)
        starts, total = [], 0
        for code in codes:
            starts.append(total)
            total += len(code) + 1
        memo = version.memo["observation-text"] = ObservationText("\n".join(codes), starts)
    return memo


def matching(code: str, pos: int) -> int:
    """The position of the bracket that closes the one at POS (`{`, `(` or `[`), or the end of CODE."""
    depth = 0
    for match in _BRACKET_RE.finditer(code, pos):
        c = match.group()
        if c in "{([":
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                return match.start()
    return len(code)


def matching_back(code: str, pos: int) -> int:
    """The position of the bracket that opens the one that closes at POS, or -1."""
    depth = 0
    for i in range(pos, -1, -1):
        c = code[i]
        if c in "})]":
            depth += 1
        elif c in "{([":
            depth -= 1
            if depth == 0:
                return i
    return -1


def callee_before(code: str, pos: int) -> tuple[str, int]:
    """(the name called just before POS: `Task` in `Task(priority: .x) {`, `track` in `t.track(shape: s) {`, and
    the position of its call's `(` or -1)."""
    i = pos - 1
    while i >= 0 and code[i].isspace():
        i -= 1
    paren = -1
    if i >= 0 and code[i] == ")":
        paren = matching_back(code, i)
        i = paren - 1
        while i >= 0 and code[i].isspace():
            i -= 1
    end = i + 1
    while i >= 0 and (code[i].isalnum() or code[i] == "_"):
        i -= 1
    return code[i + 1:end], paren


@functools.lru_cache(maxsize=64)
def _observation_closures_code(code: str) -> tuple[tuple[int, int, int], ...]:
    if "Observation" not in code and ".track" not in code:
        return ()
    spans: list[tuple[int, int, int]] = []
    for match in OBSERVATION_OPENER.finditer(code):
        if match.group().endswith("{"):
            brace = match.end() - 1
        else:  # `.track(shape: s) { apply }` or `.track(shape: s, { apply }, onChange: ...)`
            paren = code.index("(", match.start())
            close = matching(code, paren)
            inner = code.find("{", paren, close)
            if inner >= 0:
                brace = inner
            else:
                after = close + 1
                while after < len(code) and code[after].isspace():
                    after += 1
                if after >= len(code) or code[after] != "{":
                    continue
                brace = after
        spans.append((brace + 1, matching(code, brace), match.start()))
    return tuple(spans)


def observation_closures(text: ObservationText) -> list[tuple[int, int, int]]:
    """(start, end, opener position) of each observation closure's body: an `ObservationStream`, `ObservationLoop`
    or `withObservationTracking` closure, or the apply closure of `SingleArmedTracking.track(shape:)`."""
    return list(_observation_closures_code(text.code))


def observation_on_changes(text: ObservationText) -> list[tuple[int, int, int]]:
    """(`onChange:` position, body start, body end) of each will-set callback of an observation tracking:
    `withObservationTracking { } onChange: { }`, `withObservationTracking({ }, onChange: { })` and
    `SingleArmedTracking.track(shape:_:onChange:)`. An `onChange:` of any other call (a file watcher, a pointer
    hover) is a plain callback, not inside a write."""
    code, found = text.code, []
    for match in OBSERVATION_ONCHANGE.finditer(code):
        i = match.start() - 1
        while i >= 0 and code[i].isspace():
            i -= 1
        if i < 0:
            continue
        if code[i] == "}":  # the trailing-closure form: the call's last closure ends here
            opener = matching_back(code, i)
            name, paren = callee_before(code, opener)
            args = code[paren:opener] if paren >= 0 else ""
        elif code[i] == ",":  # an argument: the call's `(` is the innermost one open here
            depth, j = 0, i
            while j >= 0:
                c = code[j]
                if c in "})]":
                    depth += 1
                elif c in "{([":
                    if depth == 0:
                        break
                    depth -= 1
                j -= 1
            if j < 0 or code[j] != "(":
                continue
            name, _ = callee_before(code, j)
            args = code[j:matching(code, j)]
        else:
            continue
        if name == "withObservationTracking" or (name == "track" and re.search(r"\bshape\s*:", args)):
            brace = match.end() - 1
            found.append((match.start(), brace + 1, matching(code, brace)))
    return found


def statements_of(body: str) -> list[str]:
    """BODY's top-level statements (split at `;` and line ends outside brackets; a line that starts with `.`
    continues the one before)."""
    out, current, depth = [], [], 0
    for c in body:
        if c in "{([":
            depth += 1
        elif c in "})]":
            depth -= 1
        if depth == 0 and c in ";\n":
            out.append("".join(current))
            current = []
        else:
            current.append(c)
    out.append("".join(current))
    merged: list[str] = []
    for statement in (s.strip() for s in out):
        if not statement:
            continue
        if merged and statement.startswith("."):
            merged[-1] += statement
        else:
            merged.append(statement)
    return merged


def without_deferred(statement: str) -> str:
    """STATEMENT with the bodies of the closures it hands to a deferring call (`Task { }`, `queue.enqueue { }`)
    blanked: they run after the write."""
    out, i = [], 0
    while i < len(statement):
        if statement[i] == "{":
            end = matching(statement, i)
            name, _ = callee_before(statement, i)
            if name in DEFERRING:
                out.append("{}")
                i = end + 1
                continue
        out.append(statement[i])
        i += 1
    return "".join(out)


def computing_on_change(body: str) -> bool:
    """Whether an onChange BODY does more than mark dirty and enqueue once: besides literal dirty marks
    (`isDirty = true`) and `guard let self else { return }`, more than one statement, control flow, a declaration,
    an assignment of a value, or a walk or a read of a collection outside a deferred closure."""
    head = CLOSURE_HEAD.match(body)
    statements = [s for s in statements_of(body[head.end():] if head else body)
                  if not DIRTY_MARK.match(s) and not SELF_GUARD.match(s)]
    if not statements:
        return False
    if len(statements) > 1:
        return True
    statement = without_deferred(statements[0])
    if CONTROL.match(statement):
        return True
    if COMPUTES.search(statement):
        return True
    top = re.sub(r"==|!=|<=|>=|===|!==", "", statement)
    return "=" in top or not statement.endswith((")", "}"))


def chain_names(code: str, pos: int) -> list[str]:
    """The names of the member chain that ends just before POS, nearest first: `store.workspace.screens` before
    `.flatMap` gives [screens, workspace, store]; a call's arguments are skipped (`workspaces().map`)."""
    names, i = [], pos - 1
    while i >= 0:
        while i >= 0 and code[i] in " \t\n?!":
            i -= 1
        if i >= 0 and code[i] in ")]":
            i = matching_back(code, i) - 1
            continue
        end = i + 1
        while i >= 0 and (code[i].isalnum() or code[i] in "_$"):
            i -= 1
        if end == i + 1:
            break
        names.append(code[i + 1:end])
        while i >= 0 and code[i] in " \t\n?!":
            i -= 1
        if i < 0 or code[i] != ".":
            break
        i -= 1
    return names


def one_item_chain(names: list[str]) -> bool:
    """Whether a member chain (nearest name first) reads one item's own list: a name in it names one item."""
    return any(ONE_ITEM.search(name) for name in names)


def observation_scope_hits(version: Version) -> dict[int, int]:
    """{0-based line: 1-based line of its observation's opener} for each session-wide walk inside an observation
    closure of VERSION (an id-only map of the list passes)."""
    memo = version.memo.get("observation-scope")
    if memo is not None:
        return memo
    raw = _version_raw(version)
    if "Observation" not in raw and ".track" not in raw:
        version.memo["observation-scope"] = {}
        return {}
    text = observation_text(version)
    code, hits = text.code, {}
    spans = version.memo.get("observation-closures")
    if spans is None:
        spans = version.memo["observation-closures"] = observation_closures(text)
    if spans:
        def inside(pos: int) -> int | None:
            opener = None
            for start, end, at in spans:
                if start <= pos < end:
                    opener = at  # the innermost: spans come in source order
            return opener

        def session_wide(match: re.Match) -> bool:
            """Whether the collection MATCH names is the session's, not one item's own list."""
            name = re.match(r"\.?(\w+)", match.group())
            return name.group(1) not in ITEM_LISTS or not one_item_chain(chain_names(code, match.start() + name.end()))

        for match in SESSION_WALK.finditer(code):
            at = inside(match.start())
            if at is None or not session_wide(match) \
                    or (match.group("walk") in ("map", "compactMap") and IDS_ONLY.match(code, match.end())):
                continue
            hits.setdefault(text.line(match.start()), text.line(at) + 1)
        for match in SESSION_FOR.finditer(code):
            at = inside(match.start())
            if at is None:
                continue
            if any(session_wide(m) for m in SESSION_COLLECTION.finditer(code, match.start("seq"), match.end("seq"))):
                hits.setdefault(text.line(match.start()), text.line(at) + 1)
        for match in NESTED_WALK.finditer(code):
            at = inside(match.start())
            if at is not None and not one_item_chain(chain_names(code, match.start())):
                hits.setdefault(text.line(match.start() + match.group().index("\\")), text.line(at) + 1)
    version.memo["observation-scope"] = hits
    return hits


def session_wide_observation(version: Version, index: int) -> tuple[bool, list[int]]:
    """Whether line INDEX walks a session-wide collection inside an observation closure (and the 1-based line of
    that closure's opener: a push that opens an observation around an old walk makes it new debt)."""
    opener = observation_scope_hits(version).get(index)
    return (opener is not None, [opener] if opener is not None else [])


def computing_observation_on_change(version: Version, index: int) -> tuple[bool, list[int]]:
    """Whether the observation `onChange:` on line INDEX computes (and the 1-based lines of its body: a push that
    adds work to an old body makes it new debt). The tracked wrappers' own callbacks are their bookkeeping."""
    if version.path in OBSERVATION_WRAPPERS:
        return False, []
    memo = version.memo.get("observation-onchange")
    if memo is None:
        text = observation_text(version)
        memo = {}
        for at, start, end in observation_on_changes(text):
            body = list(range(text.line(start) + 1, text.line(min(end, len(text.code) - 1)) + 2))
            memo.setdefault(text.line(at), (computing_on_change(text.code[start:end]), body))
        version.memo["observation-onchange"] = memo
    return memo.get(index, (False, []))


# A silenced PlistBuddy read of a plist file: `PlistBuddy -c 'Print :KEY' FILE 2>/dev/null`. On a FILE that is not
# there, Print writes "File Doesn't Exist, Will Create: FILE" to stdout, so the `$(...)` takes the message as the value
# (#45226: a Release build's Screen Sharing helper got that name and its mv failed).
PLIST_PRINT = re.compile(r"PlistBuddy\b.*\bPrint\b")  # unguarded_plist_read then needs `2>/dev/null` in the command
PLIST_SILENCED = re.compile(r"2>\s*/dev/null")
PLIST_CONTINUED_LINES = 4  # a command read on through this many `\`-continued lines after its first
PLIST_FILE = re.compile(r"""PlistBuddy\s+(?:-x\s+)?(?:-c\s+(?:'[^']*'|"[^"]*")\s+)+("[^"]*"|[^\s;|)]+)""")
SHELL_FUNCTION = re.compile(r"^\s*(?:function\s+)?[\w-]+\s*\(\)\s*\{")
PLIST_GUARD_LINES = 8  # a `[[ -f FILE ]]` on the line or this many lines above it guards it
PLIST_ALLOW = re.compile(r"#\s*plist-exists:\s*\S")


def shell_code(line: str) -> str:
    """A shell line as the PlistBuddy rule reads it: a comment line reads as nothing."""
    return "" if line.lstrip().startswith("#") else line


def shell_escape_window(lines: list[str], index: int) -> list[int]:
    """The line and the one above it, whose `# plist-exists:` comment can escape it."""
    return [index] + ([index - 1] if index > 0 else [])


def unguarded_plist_read(version: Version, index: int) -> tuple[bool, list[int]]:
    """Whether the silenced Print on line INDEX reads a FILE that no `-f FILE`, `-e FILE` or `-s FILE` test on the
    line or the PLIST_GUARD_LINES above it checks (and those 1-based lines: a push that deletes the guard makes it
    new debt). For a function's argument (`"$1"`) the window stops at the read's own function line: a check of
    `"$1"` in the function above guards nothing here. A commented-out check and a `! -f` test are no check. Stdin reads no file.
    The command is read on through lines that end in `\\`, so a `2>/dev/null` or the FILE on a continued line counts
    (and those lines are in the window: an edit there rejudges the read)."""
    command, last = version.lines[index], index
    while (command.rstrip().endswith("\\") and last + 1 < len(version.lines)
           and last - index < PLIST_CONTINUED_LINES):
        last += 1
        command = command.rstrip()[:-1] + " " + version.lines[last].lstrip()
    found = PLIST_FILE.search(command)
    if (found is None or not PLIST_SILENCED.search(command[found.start():])
            or found.group(1).strip('"') in ("/dev/stdin", "-")):
        return False, []
    start, positional = index, re.search(r"\$\{?[1-9]", found.group(1)) is not None
    while start > max(0, index - PLIST_GUARD_LINES) and not (positional and SHELL_FUNCTION.search(version.lines[start])):
        start -= 1
    window = list(range(start, index + 1))
    guard = re.compile(r"(?:^|[\s\[(])(?<!!\s)-[fes]\s+" + re.escape(found.group(1)) + r"(?:\s|\]|$)")
    guarded = any(guard.search(shell_code(version.lines[j])) for j in window)
    return not guarded, [j + 1 for j in window + list(range(index + 1, last + 1))]


# default-closure-await: `name: Type = { ... await ... }` in a parameter list (a `let` or `var` with a closure value is a
# statement, not a default argument, also one inside a closure argument of the same line). One line: a default closure
# that awaits on a later line, or after a nested brace, is not seen.
DEFAULT_CLOSURE_AWAIT = (r"^(?!\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:\w+\s+)*?(?:let|var)\b).*?(?<!let\s)(?<!var\s)\b\w+\s*:\s*"
                         r"(?:(?!\b(?:let|var)\b)[^=;{])*=\s*\{[^{}]*\bawait\b")


RULES = (
    Rule("unchecked-sendable", "`@unchecked Sendable` / `nonisolated(unsafe)` without a safety argument",
         "it switches off the data-race checker; without a written argument nobody can review it",
         "an actor, a Sendable value type, or CmuxNextCompat `Mutex` around the state; when it is truly safe, "
         "say why on the declaration line or the line directly above: `// crash-allow: <the safety argument>` "
         "(crash_ratchet.py's class and escape: CI's ratchet reads the same two lines; it counts the line as a "
         "waived hit: record it with crash_ratchet.py --record-waivers)",
         "// crash-allow: <the safety argument>",
         unchecked_sendable),
    Rule("main-async", "`DispatchQueue.main.async`",
         "an untyped hop that reorders work and hides isolation (CLAUDE.md forbids it in new code)",
         "annotate the destination `@MainActor` and `await` it, or go through the scheduler (`FrameBatchQueue.enqueue`, "
         "`MainDelivery().run`, `AfterFrameCommit().run`; a direct `Task { @MainActor in` is main-hop's debt in a UI "
         "target)",
         "// main-async-allow: <the API that forces a GCD hop>",
         line_rule(r"\bDispatchQueue\.main\.async\b|\bOperationQueue\.main\.addOperation\b", "main-async-allow:")),
    Rule("combine-state", "`ObservableObject` / `@Published` / Combine state",
         "one change invalidates every observer view; CLAUDE.md requires Observation",
         "`@MainActor @Observable` models; views take `@State`, `@Bindable`, a plain `let` or "
         "`@Environment(Model.self)`",
         None,
         line_rule(r"\bObservableObject\b|@(Published|StateObject|ObservedObject|EnvironmentObject)\b"
                   r"|\.environmentObject\(|\b(PassthroughSubject|CurrentValueSubject)\b", None)),
    Rule("row-store", "A store reference stored in a list row view",
         "a row that holds a store re-renders on every change to it: N rows x every change (the 100 % CPU "
         "LazyLayoutViewCache loop, classic #2586)",
         "give the row an immutable value snapshot plus a closure action bundle; read the store above the "
         "ForEach",
         "// row-snapshot-allow: <why>",
         row_store),
    Rule("generic-class-deinit",
         "A main-actor class generic by itself or by context (nested in a generic type, extension or function) "
         "with no `nonisolated deinit` (an implicit, plain or `isolated` deinit is isolated there)",
         "swift-frontend 6.3.3 (Xcode 26.6) crashes with signal 11 in -O on the isolated deinit of a generic "
         "main-actor class (EarlyPerfInliner, isCallerAndCalleeLayoutConstraintsCompatible): the Release test build "
         "and every Release bench stop (2026-10-23: PageTestWait.Once, CloudPaneTests.Seen, ObservedMap.Slot)",
         "give it `nonisolated deinit {}` (or a nonisolated deinit that does its cleanup; not a plain or "
         "`isolated deinit`), declare the class `nonisolated`, or move it out of the generic context; "
         "check-concurrency.sh's CI crash-class rule refuses the same classes in Sources",
         "// generic-class-allow: <why this class is not main-actor isolated> (`concurrency-allow:` also works)",
         matcher_rule(Matcher(CLASS_DECL, GENERIC_CLASS_ALLOW, implicit_deinit)),
         scope=(SOURCES, TESTS)),
    Rule("expect-keypath-call",
         "A `#expect` / `#require` whose whole condition is a call with a key-path argument "
         "(`#expect(xs.allSatisfy(\\.isActive))`)",
         "Xcode 26.6's swift-testing expands it into `__checkFunctionCall` with the key path as a throwing function "
         "argument, so the expansion fails with \"call can throw, but it is not marked with 'try'\" and the whole "
         "CmuxNext test build stops on macOS 27 hosts (2026-11-26: HoverCardBodyHandOffTests from #57323 broke every "
         "suite step on the fleet; Xcode 26.3 CI compiled it)",
         "pass a closure instead of the key path (`xs.allSatisfy { $0.isActive }`), or read it into a `let` first",
         None,
         # No `?` in the receiver: swift-testing leaves an optional chain unexpanded, and
         # `try #require(a.first?.items.map(\\.id))` compiles on 26.6.
         line_rule(r"#(?:expect|require)\(\s*(?:try\s+)?(?:await\s+)?[\w.!\[\]]+\.\w+\(\s*(?:\w+:\s*)?\\\.[\w.]+\s*\)\s*[,)]", None),
         scope=(TESTS,)),
    Rule("action-wait", "An action handler that can wait: an untyped bind (`invoke:` / `run:` / `handler:` / a trailing closure) "
         "or a `.waiting` effect",
         "an untyped handler can start a Task that awaits the daemon before anything shows, and nothing in its type says so: the "
         "action misses its 10 ms budget and the regression is invisible (plans/cmux-next/zero-latency.md, the budget contract)",
         "bind with `effect:` and return what the input's turn changed: `.done`, or `daemon.intentEffect(label, intent) { ... }` "
         "(a store intent shows now; the registry sends, rolls back and reports), or `.applied(ActionConfirmation(...))` with a "
         "rollback; `.waiting(reason, work)` only when no local stand-in can exist (network, another process)",
         "// action-wait-allow: <why nothing can show before the reply>",
         line_rule(r"\.bind\([^\n]*\b(invoke|run|handler):|\.bind\([^\n]*\)\s*\{\s*(\w+|_)?\s*(,\s*\w+)*\s*in\b"
                   r"|\.waiting\(\.|\bwaitingEffect\(", "action-wait-allow:")),
    Rule("bench-hooks-shipped", "The bench configuration in a shipped build's settings",
         "CMUX_BENCH_HOOKS (reload.sh --config bench) keeps the debug.* control commands in an optimized app for "
         "the fleet benches; in a release, nightly or RC build's settings it would ship them to users",
         "build benches with `scripts/reload.sh --config bench` or a measure script's `--config=bench` only; "
         "shipped pipelines run scripts/cmux-next/check-no-bench-hooks.sh on their app",
         None,
         line_rule(r"CMUX_BENCH_HOOKS|--config[= ]bench\b", None),
         scope=SHIPPED_BUILD + (".xcconfig", "project.pbxproj")),
    Rule("plist-missing-file", "A silenced PlistBuddy `Print` of a plist file nothing checks is there",
         "on a missing file Print writes \"File Doesn't Exist, Will Create: FILE\" to stdout, and `2>/dev/null || "
         "true` keeps it: the `$(...)` gets that message as the value (#45226: a Release build's Screen Sharing "
         "helper was named after it and its mv failed the build)",
         "check the file first, on the line or in the 8 lines above: `[[ -f \"$plist\" ]] && v=\"$(... \"$plist\" "
         "2>/dev/null || true)\"`, or `[[ -f \"$1\" ]] || return 0` at the top of a reader function",
         "# plist-exists: <what made the file just above>",
         matcher_rule(Matcher(PLIST_PRINT, PLIST_ALLOW, unguarded_plist_read, shell_code, shell_escape_window)),
         scope=("scripts/", ".github/workflows/")),
    Rule("default-closure-await", "An async closure that awaits, written as a default argument",
         "the compiler copies a public function's default argument into every module that calls it, and that copy of "
         "an async closure has lost its isolation and its hop back to the caller's actor (Swift 6.3.3 and 6.4.2 with "
         "NonisolatedNonsendingByDefault, Debug and Release). The caller trusts a nonisolated(nonsending) callee to "
         "return on the caller's actor and does not hop either, so a @MainActor function goes on on the cooperative "
         "pool after the await: a data race, and a trap at the first isolation check (cmux NIGHTLY crashed at every "
         "launch, #76652: `BrowserHostProvider.init`'s default `dial`). An internal function's default is not copied "
         "today; the rule reads every access level, since `public` arrives later without a look at the defaults",
         "make the parameter optional with `= nil` and build the default in the body: `self.dial = dial ?? { try await "
         "... }` (a body is never copied); a default that is a function reference (`= Type.function`) is fine too. For "
         "work that never runs on the caller's actor, say so in the stored type (`@concurrent`): the caller then hops "
         "back itself",
         "// default-closure-allow: <why this closure cannot leave its caller's actor>",
         line_rule(DEFAULT_CLOSURE_AWAIT, "default-closure-allow:")),
    Rule("raw-observation", "A direct `withObservationTracking` outside the tracked wrappers",
         "the test that keeps a local change O(changed items) (NewTabWakesDoNotGrowWithSessionTests) counts only the "
         "trackings the wrappers arm (CmuxNextCompat `ObservationWakes`): an observer on a raw call can read the whole "
         "session and wake on every create while the count stays the same",
         "observe through a wrapper: `ObservationStream({ ... })` (or `.current` for the first value in this turn), "
         "CmuxNextCompat `SingleArmedTracking.track(shape:_:onChange:)` for a computation that also runs for other "
         "reasons, or CmuxNextBrowser's `ObservationLoop`; read only the changed item's own state in it",
         "// observation-allow: <why this tracking cannot go through a wrapper>",
         matcher_rule(Matcher(RAW_OBSERVATION, re.compile(r"//\s*observation-allow:\s*\S"), outside_observation_wrappers))),
    Rule("observation-onchange", "An observation `onChange:` that does more than mark dirty and enqueue once",
         "a `withObservationTracking` will-set callback runs synchronously inside the write that fired it (the store "
         "drain, one batch): work there runs inside every writer, unbudgeted and unowned, and a read of the model there "
         "sees it half written (plans/cmux-next/main-thread-scheduling.md G2)",
         "the `onChange:` only marks dirty (`self?.isDirty = true`, after `guard let self else { return }` if you "
         "like) and enqueues in one call: `self?.markDirty()`, `continuation.yield(())`, "
         "`Task { @MainActor in self?.arm() }`, `FrameBatchQueue.enqueue { ... }`; the read and the compute go in "
         "the deferred work, or use `ObservationStream`, which re-evaluates on the main actor after the write",
         "// onchange-allow: <why this work must run inside the write>",
         matcher_rule(Matcher(ONCHANGE_LINE, ONCHANGE_ALLOW, computing_observation_on_change))),
    Rule("observation-scope", "A walk over a session-wide collection inside an observation closure",
         "an `ObservationStream` / `ObservationLoop` / tracking closure re-runs on a change to anything it read: a walk "
         "over every workspace or tab (`workspaces`, `tabs`, `allTabs`, `screens`, a store map's `.values`) tracks "
         "k x n entries and re-runs O(session) on main for every change anywhere (the 03:03Z NIGHTLY loop; "
         "plans/cmux-next/main-thread-scheduling.md 1.4 and section 3)",
         "one observation per item: the list owner observes the list only (`ObservationTrigger(workspaces())`, "
         "`.map(\\.id)`) and hands it to `ObservedItems` / `ObservedItemsFeed` (CmuxNextCompat), whose per-item "
         "closure reads that item's fields; a wait for one id observes that id's cell, not the list",
         "// observation-scope-allow: <why the read set is bounded>",
         matcher_rule(Matcher(SCOPE_LINE, SCOPE_ALLOW, session_wide_observation, hits_for=observation_scope_hits))),
    Rule("task-priority", "A detached Task or dispatch queue without a stated priority, or at a reserved level",
         "a task or queue that does not say how much a person waits for it runs at whatever QoS it inherits: work "
         "nobody waits for competes with typing and frames, and the main thread can wait on work that runs below it "
         "(priority inversion; plans/cmux-next/PATTERNS.md P14). .userInteractive is for the main thread and the "
         "threads a frame waits for; .unspecified states nothing; .background may wait without limit",
         "say it: `Task.detached(priority: WorkPriority.bestEffort.taskPriority) { ... }` (or `.high`/`.medium`/`.utility`), "
         "`DispatchQueue.global(qos: .utility)`, `DispatchQueue(label: ..., qos: .utility)`; blocking work (file I/O, a "
         "process wait, a sync C call, a long parse) goes to `BackgroundWork.run(_:mayBlock:)` or `AsyncProcess`, never "
         "into a Task on the cooperative pool",
         "// qos-allow: <why: a frame waits for it (userInteractive), it inherits on purpose, or nothing ever waits for it (background)>",
         matcher_rule(Matcher(TASK_CALL, re.compile(r"//\s*" + re.escape(QOS_ALLOW) + r"\s*\S"), unstated_priority))),
    Rule("appkit-index", "A raw AppKit row or column index read (`.clickedRow`, `.clickedColumn`, `.selectedColumn`, "
         "`item(atRow:`, `selectedRow(inColumn:`)",
         "they are -1 when a click lands off the rows or nothing is selected, and past the end after a reload; "
         "AppKit raises NSRangeException for such an index and the app ends (#24776, NSBrowser itemAtRow:inColumn:)",
         "CmuxNextCompat's checked accessors: `table.clickedRowIfValid` / `selectedRowIfValid`, "
         "`browser.clickedItemIfValid` / `selectedItemIfValid` / `item(ifValidRow:inColumn:)`; still check the row "
         "against the model array you index",
         "// index-allow: <why the index is valid here>",
         line_rule(r"\.(clickedRow|clickedColumn|selectedColumn)\b|\bitem\(atRow:|\bselectedRow\(inColumn:",
                   "index-allow:")),
    Rule("module-strings", "A string read from `bundle: .module` (CMUX-570)",
         "the app ships English only: the other languages are downloaded packs, read through `Bundle.localizedModule` "
         "(`Bundle.module.inAppLanguage`, which also applies `app.language`); a lookup in `.module` stays English after the person's pack lands (14 came in "
         "from feat-cmux-next in the day #45928 was open)",
         "`bundle: .localizedModule` (the module's Bundle+AppLanguage.swift); in CmuxNextApp, `bundle: .module.inAppLanguage`",
         "// module-strings-allow: <why this is not a localized string (an image, a resource file)>",
         line_rule(r"\bbundle:\s*\.module\b(?!\.inAppLanguage)", "module-strings-allow:")),
    Rule("path-name-by-stat", "A file URL made only to read a path's name "
         "(`URL(fileURLWithPath: path).lastPathComponent` or `.pathExtension`)",
         "that initializer runs lstat on the path to learn whether it is a folder before it answers from the "
         "string. For another machine's folder (`/home/...` in a session row, a remote tab's cwd) macOS sends the "
         "lstat through its automounter: 7 ms blocked plus 4 ms of automountd and opendirectoryd CPU per call, "
         "once per session row on the feed's queue (cmux#47592)",
         "read the name from the string: `(path as NSString).lastPathComponent` / `.pathExtension`; when a URL is "
         "needed anyway, say what the path is (`URL(fileURLWithPath:isDirectory:)`, `URL(filePath:directoryHint:)`)",
         "// path-stat-allow: <why this path is always on this Mac's own disk and the call is off every hot path>",
         line_rule(r"\bURL\(fileURLWithPath:[^()]*\)\.(lastPathComponent|pathExtension)\b",
                   "path-stat-allow:")),
    Rule("phone-width", "An iPhone layout that assumes a phone's width: a grid with a fixed column count "
         "(`GridItem(...), count: N`, two or more literal `GridItem(.flexible())`) or a literal iPhone screen width "
         "(375, 390, 393, 402, 414, 428, 430, 440) as a width",
         "an unfolded foldable iPhone's window grows to about 800 pt (nearly square) with no rotation: a fixed "
         "column count stretches each column to twice its size, and a literal phone width lays out or draws a "
         "page at the wrong size (Leo, 2026-11-10: \"make it work for iPhone Duo as well\")",
         "columns from the width: `GridItem(.adaptive(minimum:maximum:))`, or a count computed from the live width "
         "(TabsKit `OverviewLayout.columns(width:)`); a size from the view's own bounds or `onGeometryChange`, "
         "and a readable cap (`.frame(maxWidth:)`) where text would run edge to edge",
         "// width-allow: <why this size never lays out live content (a placeholder frame replaced at layout)>",
         line_rule(r"\bGridItem\(.*\)\s*,\s*count:\s*\d|\[\s*GridItem\(\.flexible\b[^\]]*\bGridItem\(\.flexible\b"
                   r"|\bwidth:\s*(375|390|393|402|414|428|430|440)\b", "width-allow:"),
         scope=IOS_SOURCES),
    Rule("still-renderer", "A view drawn into a picture by SwiftUI's `ImageRenderer` in the iPhone app",
         "`ImageRenderer` draws only what SwiftUI draws by itself, outside any window and with its own environment: "
         "a `Menu`'s button (any view UIKit draws for SwiftUI) came out as a yellow square with a red prohibited sign, "
         "a horizontal `ScrollView` empty, a `containerRelativeFrame` zero wide (a prompt's bubble became a gray bar "
         "down the card's edge) and a `ShareLink` in the system blue, in every dock still and grid card picture "
         "(Aziz, 2026-12-04)",
         "draw it with CmuxTabsKit's `TabsKitStill.image(_:layout:output:scale:opaque:style:)`, which hosts the view "
         "as a page is (in a window of its own) and draws its layers, and watch it with `TabsKitStillWatch`; give it "
         "the app's environment it relies on (`cmuxMobileTint()`)",
         "// still-renderer-allow: <why this picture holds no UIKit-drawn view and needs nothing from the app's environment>",
         line_rule(r"\bImageRenderer\s*(<[^>]*>)?\s*\(", "still-renderer-allow:"),
         scope=IOS_SOURCES),
    Rule("still-spinner", "An indeterminate `ProgressView()` in the iPhone app",
         "it is UIKit's moving spinner: a tab's frozen preview (the dock's stills, the tab grid's card pictures) "
         "cannot draw it at rest, and the zoomed-out grid showed each running spinner as a yellow square with a red "
         "prohibited sign (Aziz, 2026-12-04: a running subagent's dots, the Working row and the system loading icon)",
         "use `CmuxSpinner` (the app's one spinner family), which draws its frame at rest in a still "
         "(`cmuxMobileStill()`, `cmuxSpinnerDrawsStill`); a view of your own that moves reads `cmuxMobileDrawsStill`",
         "// still-spinner-allow: <why this view is never drawn into a tab's preview>",
         line_rule(r"\bProgressView\s*\(\s*\)", "still-spinner-allow:"),
         scope=IOS_SOURCES),
    Rule("plus-button", "A + button drawn by hand (the pack's `.actionAdd`, an SF Symbol `plus`, or the bare + path)",
         "every + is the tab bar's New Tab + (Lawrence 2026-11-15: \"make the new tab plus button the standard for all "
         "plus buttons (abstract it into a component)\"): a hand-built one drifts in size, weight, ink and hover "
         "(the sidebar's group + was the pack's 7 pt + beside the tab bar's 9 pt one)",
         "CmuxNextDesign's `PlusButtonLook` in the control's own view (as `NewTabButtonView` hosts it), "
         "`SidebarIconButton(plus:)` in the sidebar, `PlusButton(label:)` for a plain button, or "
         "`PlusButtonLook.drawGlyph(in:center:ink:)` in a `draw(_:)`",
         "// plus-button-allow: <why this + is not a control (a menu row, a prototype)>",
         matcher_rule(Matcher(re.compile(
             r"\.actionAdd\b|\bCGPath\.addGlyph\(|\bNSImage\.addGlyph\("
             r"|systemSymbolName:\s*\"plus(\.circle|\.square)?(\.fill)?\""
             r"|\b(TitlebarBandButton|SidebarIconButton|OverflowButton|ClickableButton)\(symbol:\s*\"plus(\.circle)?(\.fill)?\""
             r"|\.setSymbol\(\"plus(\.circle)?(\.fill)?\"\)|\bImage\(systemName:\s*\"plus(\.circle)?(\.fill)?\"\)"),
             re.compile(r"//\s*plus-button-allow:\s*\S"),
             code=lambda line: "" if COMMENT_LINE.match(line) else line.split(" //")[0]))),
    Rule("undo-text-write", "Undo turned on for a text view (`allowsUndo = true`)",
         "AppKit's `string` setter replaces the text without telling the undo manager: a typing action keeps its "
         "range into the old text and Cmd-Z raises NSRangeException (#24912)",
         "write text from code only through CmuxNextDesign's `replaceAllTextUndoably(_:)` (one undo step; "
         "TextBoxTextView.replaceText, ShareCmuxMessageTextView.replaceText), then mark the line "
         "`// undo-safe: <the view's replaceText>`",
         "// undo-safe: <the view's replaceText>",
         line_rule(r"\ballowsUndo\s*=\s*true\b", "undo-safe:")),
    Rule("app-size", f"CmuxNextApp's composition root grows (in source lines: the root's wiring +{ROOT_BUDGET} per "
         f"push, moves into the root included, plus one Host file; new App files only as moves; growth of the App "
         f"and of its feature files warns)",
         "the App re-emits its whole module on every edit and ends as the composition root only (cmuxApp, "
         "AppDelegate, AppServices wiring: about 5-10k lines, perf-lead.md \"Architecture targets\")",
         f"put the logic in its domain package ({DESIGN}); the root (top-level AppDelegate, CmuxNextApp, "
         f"AppServices(+X).swift) only constructs and passes instances, and the push that adds that wiring should "
         f"move at least as many lines out of the App (a warning names the growth); a domain's one-line forwards "
         f"go in one new AppServices+<Domain>Host.swift per push (<= {HOST_FILE_MAX} source lines, only "
         "`extension AppServices: <Domain>Host { <one-line forwards> }`, no stored `let`/`var`); moves between "
         "feature files (git mv, a split; its new import lines are growth, as check-app-size.sh counts them) and "
         "out of the root into another App file are not growth (and no root shrink), moves into the root count "
         "against its budget; blank and comment lines never count",
         None,
         app_size,
         scope=(APP,),
         net=True),
    # Known gap (growth stays a warning, see the app-size values' comment; the perf cron arch report is the
    # backstop): code first added as plain members (of an `extension` of an old type, or of an old type's body)
    # gets only the growth warning, and a later push that wraps those members in place in a new `struct T { }` is
    # credited as a move in place. Likewise an `extension` of a small nested helper in ANOTHER file adds to it
    # unseen: a type's size counts only its own file's `extension` blocks.
    Rule("app-type", "A new type in a CmuxNextApp file that is not a move (top-level, a member of an "
         f"`extension`, or nested in a type or function with more than {PRIVATE_TYPE_MAX} source lines, its "
         "`extension` blocks in the file counted), in an existing file or in a new file that passes as a move",
         "the new-file rule's dodge: a type appended to an existing App file, or to a file the push moves or "
         "splits, grows a god file and the App instead of a package (CLAUDE.md: one major type per file, nested "
         "types included)",
         f"put the type in its domain package ({DESIGN}): a new App file for new code is refused too (app-size); "
         f"a private or fileprivate helper, or a type nested in another type's body, of <= {PRIVATE_TYPE_MAX} "
         "source lines (with its `extension` blocks in the file) may stay, and a helper that grows past that or "
         "loses `private` is judged whole; a type moved in from another App file (or lifted out of its outer "
         "type) passes; an escape on a type covers that type only, not the types inside it",
         TYPE_ESCAPE,
         app_type,
         scope=(APP,),
         net=True),
)


# ---------------------------------------------------------------- session-scale wakes (perf classes, 2026-12-03)
# A session of about 1,200 workspaces kept its main thread busy in 95% of the samples while the person did nothing.
# No one bug: a few classes of small mistakes, each in many places, all breaking one law: a change that touches one
# item does work that grows with the session. These rules refuse the classes a line can show (scripts/cmux-next/
# guardrails.py --tree-hits RULE lists today's hits; base debt never refuses, as for every line rule). The classes
# no lexical rule can see are guarded by their effect: `ObservationWakes` (NewTabWakesDoNotGrowWithSessionTests) and
# scripts/cmux-next/scale-interaction-bench.py (plans/cmux-next/main-thread-scheduling.md 1.4).
#
# The file is read as one string of code (observation_text: comments dropped, string contents blanked), so a
# declaration, a closure or a condition may span lines.
TYPE_OPENER = re.compile(r"(?<![\w.@])(?P<kw>class|struct|enum|actor|extension|protocol)\s+"
                         r"(?!(?:func|var|let|subscript|init|deinit|override|static|final|private)\b)(?P<name>[A-Za-z_][\w.]*)")
FUNCTION_HEAD = re.compile(r"(?<![\w.])(?:func\s+[^\s(<]+|init\s*[?!]?|deinit|subscript|get|set|didSet|willSet|_modify|_read)"
                           r"(?![\w])")
STORED_VAR = re.compile(r"(?<![\w.])var\s+(?P<name>[A-Za-z_]\w*)\s*(?::\s*(?P<type>[^={]+?))?\s*(?:=(?P<init>[^{]*?))?\s*"
                        r"(?P<brace>\{)?\s*$")
COLLECTION_TYPE = re.compile(r"^\s*(?:\[|(?:Swift\.)?(?:Set|Dictionary|Array|ContiguousArray|OrderedSet|OrderedDictionary)\s*<)")
COLLECTION_INIT = re.compile(r"^\s*(?:\[|(?:Set|Dictionary|Array|ContiguousArray|OrderedSet|OrderedDictionary)\b"
                             r"\s*(?:<[^>]*>)?\s*\()")
OBSERVABLE_CLASS = re.compile(r"@Observable(?![\w])(?:\s+(?:@\w+(?:\([^()]*\))?|public|package|internal|private|"
                              r"fileprivate|open|final|nonisolated))*\s+class\s+(?P<name>[A-Za-z_]\w*)")


class TypeSpan(NamedTuple):
    """One type or extension body in a file's code string: its keyword, its (last) name, the declaration's start,
    the body's `{` and the position of its `}`."""
    kw: str
    name: str
    head: int
    brace: int
    end: int


def type_spans(text: ObservationText) -> list[TypeSpan]:
    """Every type and extension body of TEXT, in source order (an `extension A.B` is named `B`)."""
    code, spans = text.code, []
    for match in TYPE_OPENER.finditer(code):
        brace = code.find("{", match.end())
        if brace < 0 or any(c in code[match.end():brace] for c in "};=") \
                or (match.group("kw") == "class" and re.match(r"\s*(?:func|var|let)\b", code[match.end():])):
            continue
        spans.append(TypeSpan(match.group("kw"), match.group("name").rsplit(".", 1)[-1], match.start(), brace,
                              matching(code, brace)))
    return spans


def innermost_type(spans: list[TypeSpan], pos: int) -> TypeSpan | None:
    inner = None
    for span in spans:
        if span.brace < pos < span.end:
            inner = span  # source order: a later span that holds POS is nested in the earlier one
    return inner


@functools.lru_cache(maxsize=16)
def _brace_tree(code: str) -> tuple[list[int], list[int], list[int]]:
    """Every `{` of CODE in order, the position of its `}` (len(code) when unclosed) and its parent's index (-1)."""
    opens: list[int] = []
    closes: list[int] = []
    parent: list[int] = []
    stack: list[int] = []
    for match in re.finditer(r"[{}]", code):
        if match.group() == "{":
            parent.append(stack[-1] if stack else -1)
            stack.append(len(opens))
            opens.append(match.start())
            closes.append(len(code))
        elif stack:
            closes[stack.pop()] = match.start()
    return opens, closes, parent


def enclosing_braces(code: str, pos: int, stop: int = 0) -> list[int]:
    """The positions of the `{` blocks open at POS, innermost first (back to STOP). Every block that holds POS is
    the last `{` before POS or one of its ancestors, so a lookup costs the nesting depth, not the file."""
    opens, closes, parent = _brace_tree(code)
    found, k = [], bisect.bisect_left(opens, pos) - 1
    while k >= 0 and opens[k] >= stop:
        if closes[k] >= pos:
            found.append(opens[k])
        k = parent[k]
    return found


def block_head(code: str, brace: int) -> str:
    """The code before the `{` at BRACE back to the previous statement boundary (`{`, `}` or `;` outside brackets):
    a declaration's signature, a control statement's condition or the call a trailing closure belongs to."""
    depth, i = 0, brace - 1
    while i >= 0:
        c = code[i]
        if c in ")]":
            depth += 1
        elif c in "([":
            if depth == 0:
                break
            depth -= 1
        elif depth == 0 and c in "{};":
            break
        i -= 1
    return code[i + 1:brace]


def enclosing_function(code: str, pos: int, stop: int = 0) -> tuple[int, str] | None:
    """(the `{` of the function, initializer or accessor POS is in, its head), or None at type level."""
    for brace in enclosing_braces(code, pos, stop):
        head = block_head(code, brace)
        if FUNCTION_HEAD.search(head) and not re.search(r"\b(?:if|guard|while|for|switch)\b", head.split("(")[0]):
            return brace, head
    return None


_MEMBER_SEP_RE = re.compile(r"[{}()\[\];\n]")
_ATTR_ONLY_RE = re.compile(r"(?:@\w+(?:\([^()]*\))?\s*)+")


def type_members(code: str, span: TypeSpan) -> list[tuple[int, str]]:
    """(position, text) of each depth-1 statement of SPAN's body, attribute-only lines joined to the next."""
    out, depth, start, pending = [], 0, span.brace + 1, ""
    end = span.end
    for match in _MEMBER_SEP_RE.finditer(code, start, end):
        c = match.group()
        if c in "{([":
            depth += 1
        elif c in "})]":
            depth -= 1
        elif depth == 0:
            i = match.start()
            raw = code[start:i]
            statement = raw.strip()
            if statement:
                if _ATTR_ONLY_RE.fullmatch(statement):
                    pending += statement + " "
                else:
                    out.append((start + len(raw) - len(raw.lstrip()) - len(pending), pending + statement))
                    pending = ""
            start = i + 1
    if depth == 0 and start <= end:
        raw = code[start:end]
        statement = raw.strip()
        if statement and not _ATTR_ONLY_RE.fullmatch(statement):
            out.append((start + len(raw) - len(raw.lstrip()) - len(pending), pending + statement))
    return out


class ObservedStore(NamedTuple):
    """An `@Observable` class: its name and its observed stored collections {name: position of the declaration}."""
    name: str
    collections: dict[str, int]


def observed_stores(text: ObservationText, spans: list[TypeSpan] | None = None) -> dict[str, ObservedStore]:
    """{class name: ObservedStore} for each `@Observable` class TEXT declares."""
    code, found = text.code, {}
    if "@Observable" not in code:
        return found
    if spans is None:
        spans = type_spans(text)
    for match in OBSERVABLE_CLASS.finditer(code):
        span = next((s for s in spans if s.head <= match.end() <= s.brace and s.name == match.group("name")), None)
        if span is None:
            continue
        collections = {}
        for pos, statement in type_members(code, span):
            if "@ObservationIgnored" in statement or re.search(r"\b(?:static|class|lazy|let)\b(?!\s*\()",
                                                                statement.split("var", 1)[0]):
                continue
            decl = STORED_VAR.search(statement.split("{", 1)[0] + ("{" if "{" in statement else ""))
            if decl is None or not re.match(r"^(?:@\w+(?:\([^()]*\))?\s+|(?:public|package|internal|private|fileprivate|"
                                            r"open|final|nonisolated)(?:\(set\))?\s+)*var\b", statement):
                continue
            body = statement.split("{", 1)[1] if "{" in statement else ""
            if decl.group("brace") and decl.group("init") is None and not re.match(r"\s*(?:didSet|willSet)\b", body):
                continue  # computed
            kind, init = decl.group("type") or "", decl.group("init") or ""
            if COLLECTION_TYPE.match(kind) or (not kind and COLLECTION_INIT.match(init)):
                collections[decl.group("name")] = pos + statement.index(decl.group("name"), statement.index("var"))
        found[span.name] = ObservedStore(span.name, collections)
    return found


class ObservedTypes:
    """Which `@Observable` classes hold which observed stored collections, at one revision (the quiet-write rule).

    KNOWN holds the classes the push's own files declare at that revision. A class an extension names that KNOWN
    lacks is looked up once in the revision's `Name.swift` files (CLAUDE.md: one major type per file, named after
    the type), as GenericTypes does; a class declared in a file of another name is not found (fail open).
    """

    def __init__(self, repo: Path | None, rev: str | None, texts: list[str], complete: bool = False):
        self.repo, self.rev = repo, rev
        self.texts = [text for text in texts if "@Observable" in text]
        self.known: dict[str, ObservedStore] | None = None
        self.complete = complete  # TEXTS hold every Sources file (--tree-hits): a name they lack is not looked up
        self.looked: dict[str, ObservedStore | None] = {}
        self.tree: list[str] | None = None

    def get(self, name: str) -> ObservedStore | None:
        if self.known is None:  # parsed on the first extension with a candidate write, not per push
            self.known = {}
            for text in self.texts:
                self.known.update(observed_stores(observation_text(Version("", text.split("\n"), set()))))
        if name in self.known or self.complete:
            return self.known.get(name)
        if name not in self.looked:
            self.looked[name] = self.declared(name)
        return self.looked[name]

    def declared(self, name: str) -> ObservedStore | None:
        if self.repo is None or self.rev is None:
            return None
        if self.tree is None:
            self.tree = git(self.repo, "ls-tree", "-r", "--name-only", self.rev, "--", SOURCES, check=False).split("\n")
        paths = [p for p in self.tree if p.rsplit("/", 1)[-1] == f"{name}.swift"]
        for text in blobs(self.repo, [(self.rev, p) for p in paths]).values():
            store = observed_stores(observation_text(Version("", text.split("\n"), set()))).get(name)
            if store is not None:
                return store
        return None


# ---- quiet-write (class A)
# A write to an observed stored property notifies every observer that read it, whether or not the value changed:
# `removeValue(forKey:)` of an absent key, `[key] = nil` of an absent key, `x = x.filter { }` that kept everything,
# `removeAll(where:)` that matched nothing, `remove(_:)` of a missing member. Observation cannot tell; the write is
# the wake (CloudFrontedChats.gone: 13% of the busy samples, every closed tab re-ran every sidebar row).
QUIET_WRITE_ALLOW = re.compile(r"//\s*quiet-write-allow:\s*\S")
QUIET_WRITE_LINE = re.compile(r"\.\s*(?:removeValue\s*\(\s*forKey|removeAll\s*\(\s*where|remove\s*\((?!\s*at\s*:))"
                              r"|\]\s*=\s*nil\b|=\s*(?:self\s*\.\s*)?\w+\s*\.\s*filter\b")
_QW_REMOVE = re.compile(r"\.\s*(?:removeValue\s*\(\s*forKey|removeAll\s*\(\s*where|remove\s*\((?!\s*at\s*:))")
_QW_NIL = re.compile(r"\]\s*=\s*nil\b")
_QW_FILTER = re.compile(r"=\s*(?:self\s*\.\s*)?\w+\s*\.\s*filter\b")


def _has_quiet_write(code: str, start: int = 0, end: int | None = None) -> bool:
    hi = len(code) if end is None else end
    if code.find("remove", start, hi) >= 0 and _QW_REMOVE.search(code, start, hi):
        return True
    if code.find("filter", start, hi) >= 0 and _QW_FILTER.search(code, start, hi):
        return True
    if code.find("nil", start, hi) >= 0 and code.find("]", start, hi) >= 0 and _QW_NIL.search(code, start, hi):
        return True
    return False
# A condition, or a loop over a sequence (`for key in gone`, where `gone` came from the collection): either reads it.
CONDITION = re.compile(r"(?<![\w.])(?:if|guard|while|where|switch|for)\b(?P<cond>[^{]*)")
RECEIVER = r"(?:(?<=self\.)|(?<=self\?\.)|(?<=self!\.)|(?<![\w.$]))"


def quiet_writes(code: str, name: str, start: int, end: int) -> list[tuple[int, str, str]]:
    """(position, kind, key text) of each write to the observed collection NAME of `self` in CODE[START:END] that may
    change nothing. A toggle (`if xs.remove(x) == nil { xs.insert(x) }`) always changes it and is left out."""
    if code.find(name, start, end) < 0:
        return []
    out = []
    esc = re.escape(name)
    head = RECEIVER + esc
    for match in re.compile(head + r"\s*\.\s*(?P<call>removeValue\s*\(\s*forKey\s*:|removeAll\s*\(\s*where\s*:|"
                            r"remove\s*\((?!\s*at\s*:))").finditer(code, start, end):
        close = matching(code, code.index("(", match.start("call")))
        after = code[close + 1:close + 200]
        toggle = re.match(r"\s*==\s*nil\s*\{", after)
        if toggle and re.search(head + r"\s*\.\s*insert\s*\(", after[:matching(after, toggle.end() - 1)]):
            continue
        out.append((match.start(), match.group("call").split("(")[0].strip(), code[match.end():close].strip()))
    for match in re.compile(head + r"\s*\[").finditer(code, start, end):
        close = matching(code, match.end() - 1)
        if re.match(r"\s*=\s*nil\b", code[close + 1:close + 12]):
            out.append((match.start(), "[key] = nil", code[match.end():close].strip()))
    for match in re.compile(head + r"\s*=\s*(?:self\s*\.\s*)?" + esc + r"\s*\.\s*filter\b").finditer(code, start, end):
        out.append((match.start(), "= filter", ""))
    return out


def just_added(code: str, name: str, body: int, pos: int, key: str) -> bool:
    """Whether the function, between its `{` at BODY and POS, put KEY into NAME (`xs[key] = v`, `xs.insert(key)`): the
    removal then undoes that write, so it changes the value (a `defer { busy.remove(key) }` after `busy.insert(key)`)."""
    if not key:
        return False
    key = re.escape(key)
    pattern = re.compile(RECEIVER + re.escape(name) + rf"\s*(?:\[\s*{key}\s*\]\s*=(?!=)\s*(?!nil\b)|\.\s*insert\s*\(\s*{key}\s*\))")
    for match in pattern.finditer(code, body, pos):
        # Only a write whose block holds the removal too: one in a sibling branch (`if on { xs.insert(x) } else {
        # xs.remove(x) }`) did not run before it.
        block = (enclosing_braces(code, match.start(), body) or [body])[0]
        if matching(code, block) > pos:
            return True
    return False


def quiet_write_guarded(code: str, name: str, body: int, pos: int) -> bool:
    """Whether a condition between the function's `{` at BODY and POS reads NAME, or a local made from NAME there."""
    before = code[body:pos]
    names = {name}
    for bound in re.finditer(r"\b(?:let|var)\s+(\w+)\s*(?::[^=]*)?=([^\n;]*)", before):
        if re.search(rf"\b{re.escape(name)}\b", bound.group(2)):
            names.add(bound.group(1))
    reads = re.compile(r"\b(?:" + "|".join(re.escape(n) for n in names) + r")\b")
    for match in CONDITION.finditer(before):
        if reads.search(match.group("cond")):
            return True
    # The write is itself the else branch of a read: `x[k] == nil ? ... : write`, `cond && x.contains(k)`.
    line_start = before.rfind("\n") + 1
    return bool(re.search(r"(?:\?|&&|\|\|)", before[line_start:]) and reads.search(before[line_start:]))


def shadowed(code: str, name: str, function: tuple[int, str] | None, pos: int) -> bool:
    """Whether NAME at POS (no `self.`) is a local or a parameter of the enclosing function, not the property."""
    if re.search(r"self\s*[?!]?\s*\.\s*$", code[max(0, pos - 8):pos]):
        return False
    if function is None:
        return False
    brace, head = function
    if re.search(rf"[(,]\s*(?:\w+\s+)?{re.escape(name)}\s*:", head):
        return True
    return bool(re.search(rf"\b(?:let|var)\s+(?:\([^)]*\b)?{re.escape(name)}\b|\b{re.escape(name)}\s*(?:,\s*\w+\s*)*\bin\b",
                          code[brace:pos]))


def quiet_write_hits(version: Version) -> dict[int, list[int]]:
    """{0-based line: 1-based context lines} for each write in VERSION to an observed stored collection of an
    `@Observable` class (declared here, or found by ObservedTypes for an extension) that may change nothing: no
    condition before it in its function reads the collection. Writes in `init` and `deinit` notify nobody."""
    memo = version.memo.get("quiet-write")
    if memo is not None:
        return memo
    hits: dict[int, list[int]] = {}
    raw = _version_raw(version)
    if ("class" not in raw and "extension" not in raw) or (
        "remove" not in raw and "filter" not in raw and "nil" not in raw
    ):
        version.memo["quiet-write"] = hits
        return hits
    text = observation_text(version)
    code = text.code
    if not _has_quiet_write(code):
        version.memo["quiet-write"] = hits
        return hits
    spans = _spans(version)
    local = observed_stores(text, spans=spans)
    resolver = version.observed
    for span in spans:
        if span.kw not in ("class", "extension"):
            continue
        if not _has_quiet_write(code, span.brace, span.end):
            continue
        store = local.get(span.name) or (resolver.get(span.name) if span.kw == "extension" and resolver else None)
        if store is None or not store.collections:
            continue
        for name, declared in store.collections.items():
            for pos, kind, key in quiet_writes(code, name, span.brace, span.end):
                if innermost_type(_spans(version), pos) is not span:
                    continue
                function = enclosing_function(code, pos, span.brace)
                if function is None or re.search(r"(?<![\w.])(?:init|deinit)\b", function[1]) and not re.search(
                        r"\bfunc\b", function[1]):
                    continue
                if shadowed(code, name, function, pos) or quiet_write_guarded(code, name, function[0], pos) \
                        or just_added(code, name, function[0], pos, key):
                    continue
                context = [text.line(span.head) + 1, text.line(function[0]) + 1]
                if span.name in local:  # the declaration and the line above it (an `@ObservationIgnored` a push drops)
                    context += [text.line(declared) + 1, text.line(declared)]
                hits.setdefault(text.line(pos), list(range(context[1], text.line(pos) + 1)) + context)
    version.memo["quiet-write"] = hits
    return hits


def _spans(version: Version) -> list[TypeSpan]:
    spans = version.memo.get("type-spans")
    if spans is None:
        spans = version.memo["type-spans"] = type_spans(observation_text(version))
    return spans


def quiet_observed_write(version: Version, index: int) -> tuple[bool, list[int]]:
    context = quiet_write_hits(version).get(index)
    return (context is not None, context or [])


# ---- observable-generic (class C)
# An `@Observable` class generic by its own parameters or by context (nested in a generic type, an extension of one or
# a generic function): the macro's accessors pass `\.property` key paths to the registrar, and a key path through a
# generic type is instantiated at run time on every access (`swift_getKeyPath`), not once as a static object. One such
# class (ObservedMap, read per sidebar row) cost 10% of the busy main thread at 1,200 workspaces. The class is found as
# generic-class-deinit finds it (swift_scope.generic_context).
OBSERVABLE_GENERIC_ALLOW = re.compile(r"//\s*observable-generic-allow:\s*\S")
ATTRIBUTES_ONLY = re.compile(rf"^\s*(?:{ATTRIBUTE}\s*)+$")


def generic_observable(version: Version, index: int) -> tuple[bool, list[int]]:
    """Whether line INDEX declares an `@Observable` class that is generic by itself or by context (and the 1-based
    lines that make it so: its attribute lines and the generic declarations around it)."""
    lines = version.lines
    code = code_of(lines[index])
    match = CLASS_DECL.search(code)
    if match is None:
        return False, []
    keyword = match.start("kw")
    attributes, j = code[:keyword], index - 1
    while j >= 0 and (COMMENT_LINE.match(lines[j]) or ATTRIBUTES_ONLY.match(code_of(lines[j]))):
        attributes = code_of(lines[j]) + " " + attributes
        j -= 1
    if not re.search(r"@Observable(?![\w])", attributes):
        return False, []
    if "generic" not in version.memo:
        version.memo["generic"] = swift_scope.generic_names("\n".join(lines))
    local, types = version.memo["generic"], version.types
    own = GENERIC_TYPE.match(code, keyword) is not None
    context = swift_scope.generic_context(lines, index, code[:keyword],
                                          lambda name: name in local or (types is not None and name in types))
    if not own and not context:
        return False, []
    return True, [number for number, _ in context] + list(range(j + 2, index + 2))


# ---- per-call-formatter / hot-path-ffi (class D)
# A formatter or a regular expression made per call: its init loads locale data or compiles the pattern each time (a
# date formatter per Home row). A JSON encode, an FFI call and a JSON decode per call (`isNewTabPage` per sidebar row
# per pass: 1.7%; WindowRules.call made a new encoder and decoder per call). The formatters are refused in any function
# body (a `static let`, a stored property's initializer, an `init` and file scope make one per process or per
# instance); the JSON coders and FFI rule calls, common in one-shot paths (500+ of each), only in a function marked
# `// perf-hot:` or in a list row view (row_spans), the places a reader knows run per item.
FORMATTER_ALLOW = re.compile(r"//\s*per-call-formatter-allow:\s*\S")
FORMATTER = re.compile(r"(?<![\w.])(?:(?:DateFormatter|NumberFormatter|ISO8601DateFormatter|RelativeDateTimeFormatter|"
                       r"DateComponentsFormatter|DateIntervalFormatter|ByteCountFormatter|MeasurementFormatter|ListFormatter|"
                       r"PersonNameComponentsFormatter)\s*\(\s*\)|(?P<regex>NSRegularExpression\s*\(\s*pattern\s*:|Regex\s*\())")
HOT_FFI_ALLOW = re.compile(r"//\s*hot-path-ffi-allow:\s*\S")
HOT_FFI = re.compile(r"(?<![\w.])(?:JSONEncoder|JSONDecoder|PropertyListEncoder|PropertyListDecoder)\s*\(\s*\)"
                     r"|(?<![\w.])\w*(?:FFI|Rules)\s*(?:\(\s*\))?\s*\.\s*(?:call|callData)\s*[(<]|\bWindowRules\s*\(\s*\)\s*\.")
COMPUTED_HEAD = re.compile(r"(?<![\w.])var\s+\w+\s*:[^=]*$")


def function_body_of(version: Version, pos: int) -> tuple[int, str] | None:
    """The function, accessor or computed property whose body holds POS (an `init` or `deinit` counts as none: it runs
    once per instance), or None at file or type level (a `static let`, a stored property's initializer)."""
    code = observation_text(version).code
    for brace in enclosing_braces(code, pos):
        head = block_head(code, brace)
        if re.search(r"(?<![\w.])(?:init\s*[?!]?\s*[(<]|deinit\b)", head) and not re.search(r"\bfunc\b", head):
            return None
        if (FUNCTION_HEAD.search(head) and not re.search(r"\b(?:if|guard|while|for|switch)\b", head.split("(")[0])) \
                or COMPUTED_HEAD.search(head):
            return brace, head
    return None


def literal_pattern(code: str, start: int, function: int) -> bool:
    """Whether the regex built at START takes a pattern known when the code is written: a string literal, or a local
    `let` bound to one in the function from FUNCTION on (a pattern from an argument cannot be made once)."""
    paren = code.find("(", start)
    arg = code[paren + 1:matching(code, paren)]
    arg = re.sub(r"^\s*pattern\s*:\s*", "", arg).strip()
    if re.match(r'^#*"', arg):
        return True
    name = re.match(r"^(\w+)\s*$", arg)
    return bool(name and re.search(rf"\blet\s+{re.escape(name.group(1))}\s*(?::[^=]*)?=\s*#*\"", code[function:start]))


def per_call_formatter_hits(version: Version) -> dict[int, list[int]]:
    hits = version.memo.get("per-call-formatter")
    if hits is None:
        raw = _version_raw(version)
        if "Formatter" not in raw and "RegularExpression" not in raw and "Regex" not in raw:
            version.memo["per-call-formatter"] = {}
            return {}
        text = observation_text(version)
        hits = {}
        for match in FORMATTER.finditer(text.code):
            function = function_body_of(version, match.start())
            if function is None or (match.group("regex") and not literal_pattern(text.code, match.start(), function[0])):
                continue
            hits.setdefault(text.line(match.start()), [text.line(function[0]) + 1])
        version.memo["per-call-formatter"] = hits
    return hits


def per_call_formatter(version: Version, index: int) -> tuple[bool, list[int]]:
    """Whether line INDEX makes a formatter (or a regex from a known pattern) inside a function body."""
    context = per_call_formatter_hits(version).get(index)
    return (context is not None, context or [])


def hot_path_ffi(version: Version, index: int) -> tuple[bool, list[int]]:
    """Whether line INDEX (a JSON coder or an FFI rules call) is in a `// perf-hot:` function or a list row view (and the
    1-based line of that marker or row declaration: a push that adds the marker around old code judges it)."""
    spans = version.memo.get("hot-spans")
    if spans is None:
        spans = [(m.span, m.line) for m in perf_hot_markers(version.lines) if m.span is not None]
        spans += [((first, last), first) for first, last in row_spans(version)]
        version.memo["hot-spans"] = spans
    for (first, last), marker in spans:
        if first <= index + 1 <= last:
            return True, [marker, first]
    return False, []


# ---- store-scan (class G)
# A find by id over every workspace (or every tab of every workspace) of the store, where the store answers the same
# question from its index: per sidebar row or per action it is O(session) each time (`allWorkspaces.first(where:)`,
# `workspaces.flatMap(\.screens).first`). Only a find on the store's own collections (a `store.`, `machines.` or
# `topology.` chain, or `workspaces` in DaemonStore itself) whose predicate compares an indexed key (`id`, `resourceID`,
# `key`) or holds a tab or screen; a sidebar group's own list, a wire reply's list and an index position
# (`firstIndex`) have no index and pass.
STORE_SCAN_ALLOW = re.compile(r"//\s*store-scan-allow:\s*\S")
STORE_SCAN_LINE = re.compile(r"\b(?:workspaces|allWorkspaces)\b")
STORE_FIND = re.compile(r"\b(?P<name>workspaces|allWorkspaces)\b(?:\s*\(\s*\))?(?P<chain>(?:\s*\.\s*(?:lazy|values)\b|\s*\.\s*flatMap\s*"
                        r"\(\s*\\\s*\.\s*(?:screens|panes|tabs)\s*\))*)\s*\.\s*(?P<op>first|last|contains|filter)\s*(?:\(\s*where\s*:\s*)?(?=\{)")
STORE_OWNERS = frozenset({"store", "machines", "topology"})
INDEXED_KEY = re.compile(r"\.\s*(?:id|resourceID|key)\b(?:\s*[?!]?\s*\.\s*rawValue)?\s*==|==\s*\$0\s*\.\s*(?:id|resourceID|key)\b|===")


def store_scan_hits(version: Version) -> dict[int, list[int]]:
    hits = version.memo.get("store-scan")
    if hits is not None:
        return hits
    raw = _version_raw(version)
    if "workspaces" not in raw and "allWorkspaces" not in raw:
        version.memo["store-scan"] = {}
        return {}
    text = observation_text(version)
    code, hits = text.code, {}
    for match in STORE_FIND.finditer(code):
        names = chain_names(code, match.start("name") + len(match.group("name")))
        owner = names[1] if len(names) > 1 else None
        in_store = owner is None and (innermost_type(_spans(version), match.start()) or TypeSpan("", "", 0, 0, 0)).name == "DaemonStore"
        if not (owner in STORE_OWNERS or match.group("name") == "allWorkspaces" or in_store):
            continue
        brace = code.find("{", match.end() - 1)
        predicate = code[brace:matching(code, brace)]
        if not INDEXED_KEY.search(predicate) or re.search(r"\b\w*Groups\b", predicate):
            continue
        hits.setdefault(text.line(match.start()), [])
    version.memo["store-scan"] = hits
    return hits


def store_scan(version: Version, index: int) -> tuple[bool, list[int]]:
    return (index in store_scan_hits(version), [])


# ---- item-shared-read (class B)
# A per-item observation that reads a value every item shares: one write to it wakes every item (a per-workspace name
# read falling back to `windows.active`, a per-workspace observer reading `registry.value.owner(of:)` for the per-key
# `registry.owner(ofWorkspace:)`, a per-workspace reader reading the whole settings snapshot). Only the item closure of
# `ObservedItems` / `ObservedItemsFeed` (CmuxNextCompat), where the code says the closure is per item, and only reads
# that are shared by name: a settings `snapshot`, `windows.active`, a whole registry's `.value.<call>`, the session's
# `workspaces` / `allWorkspaces`, each not reached through the item itself. Most per-item work calls a helper; a read
# there is not seen (ObservationWakes is the guard).
ITEM_SHARED_ALLOW = re.compile(r"//\s*item-shared-read-allow:\s*\S")
ITEM_CLOSURE = re.compile(r"\bitem\s*:\s*\{")
SHARED_READ = re.compile(r"\b(?P<name>snapshot|active|allWorkspaces|workspaces)\b(?!\s*:)|\.\s*(?P<value>value)\s*\.\s*\w+\s*\(")
SHARED_LINE = re.compile(r"\b(?:snapshot|active|allWorkspaces|workspaces|value)\b")


def item_shared_read_hits(version: Version) -> dict[int, list[int]]:
    hits = version.memo.get("item-shared-read")
    if hits is not None:
        return hits
    hits = {}
    if "ObservedItems" not in _version_raw(version):
        version.memo["item-shared-read"] = hits
        return hits
    text = observation_text(version)
    code = text.code
    if "ObservedItems" in code:
        for opener in ITEM_CLOSURE.finditer(code):
            # Only an argument of an ObservedItems / ObservedItemsFeed call.
            depth, j = 0, opener.start() - 1
            while j >= 0:
                if code[j] in ")]}":
                    depth += 1
                elif code[j] in "([{":
                    if depth == 0:
                        break
                    depth -= 1
                j -= 1
            if j < 0 or code[j] != "(" or not re.search(r"\bObservedItems(?:Feed)?\s*(?:<[^()]*>)?\s*$", code[max(0, j - 200):j]):
                continue
            brace = opener.end() - 1
            end = matching(code, brace)
            head = CLOSURE_HEAD.match(code[brace + 1:end])  # `^` would not match at a `pos` offset
            params = set(re.findall(r"\w+", head.group().rsplit("in", 1)[0])) if head else set()
            params |= {"$0", "$1"}
            for read in SHARED_READ.finditer(code, brace, end):
                at = read.start("value") if read.group("value") else read.start("name")
                names = chain_names(code, at + len(read.group("value") or read.group("name")))
                if any(n in params for n in names[1:]) or (read.group("name") == "active" and "windows" not in names[1:2]):
                    continue
                if read.group("name") == "snapshot" and not names[1:]:
                    continue  # a local named `snapshot`
                hits.setdefault(text.line(at), [text.line(opener.start()) + 1])
    version.memo["item-shared-read"] = hits
    return hits


def item_shared_read(version: Version, index: int) -> tuple[bool, list[int]]:
    context = item_shared_read_hits(version).get(index)
    return (context is not None, context or [])


# ---- nested-tracking (class E)
# An observation tracking armed while another runs: Observation merges the inner access list into the outer one by
# copying it, so a tracked build that rebuilds k items, each tracked on its own, costs O(k x what the outer read) and the
# outer tracking also wakes on every field the inner ones read (the control snapshot publisher built each workspace's
# titles inside its tracking: 4% of a busy main thread at 1,200 workspaces). Lexical only: an observation opener inside
# an observation closure, or a call there to a function of the same file (bare, `self.` or `Self.`) that arms one. A
# tracking armed by a function of another file is not seen: ObservationWakes and the bench measure it.
NESTED_TRACKING_ALLOW = re.compile(r"//\s*nested-tracking-allow:\s*\S")
NESTED_TRACKING_LINE = re.compile(r"\b(?:ObservationStream|ObservationLoop|withObservationTracking|track)\b|\w\s*\(")


def nested_tracking_hits(version: Version) -> dict[int, list[int]]:
    hits = version.memo.get("nested-tracking")
    if hits is not None:
        return hits
    hits = {}
    if version.path not in OBSERVATION_WRAPPERS:
        raw = _version_raw(version)
        if "Observation" not in raw and ".track" not in raw:
            version.memo["nested-tracking"] = hits
            return hits
        text = observation_text(version)
        code = text.code
        spans = version.memo.get("observation-closures")
        if spans is None:
            spans = version.memo["observation-closures"] = observation_closures(text)
        if spans:
            openers = [m.start() for m in OBSERVATION_OPENER.finditer(code)]
            arming = set()
            for match in re.finditer(r"\bfunc\s+(\w+)[^{]*\{", code):
                end = matching(code, match.end() - 1)
                if any(match.end() <= o < end for o in openers):
                    arming.add(match.group(1))
            calls = re.compile(r"(?:(?<![\w.])|(?<=self\.)|(?<=Self\.))(" + "|".join(map(re.escape, sorted(arming))) + r")\s*\(") \
                if arming else None
            for start, end, at in spans:
                found = [o for o in openers if start <= o < end]
                if calls is not None:
                    found += [m.start() for m in calls.finditer(code, start, end)]
                for pos in found:
                    hits.setdefault(text.line(pos), [text.line(at) + 1])
    version.memo["nested-tracking"] = hits
    return hits


def nested_tracking(version: Version, index: int) -> tuple[bool, list[int]]:
    context = nested_tracking_hits(version).get(index)
    return (context is not None, context or [])


# ---- main-hop-per-item (class F)
# One main-actor hop per item of a loop: N tasks queued for one change (1,200 `Task { @MainActor in }` from one shared
# write staling 1,200 cache entries), each a turn of the main actor outside the scheduler. main-hop refuses a direct hop
# in a UI target; this one refuses it in a loop body in any target, escapes included, since the count is the defect. A
# `for await` loop (one hop per event, not per item) and a hop inside a callback the loop only registers pass.
MAIN_HOP_LOOP_ALLOW = re.compile(r"//\s*main-hop-per-item-allow:\s*\S")
LOOP_HOP = re.compile(r"(?<![\w.])Task(?:\.detached)?\s*(?:\([^{}]*\))?\s*\{\s*(?:\[[^\]]*\]\s*)?@MainActor\b|\bMainActor\.run\b")
LOOP_HEAD = re.compile(r"^\s*(?:\w+\s*:\s*)?for\b(?!\s+(?:try\s+)?await\b)[^{]*\bin\b|\.\s*forEach\s*$")
CONTROL_HEAD = re.compile(r"^\s*(?:\}\s*)?(?:if|else|guard|switch|case|default|do|catch|defer|repeat|while)\b|^\s*(?:\}\s*)?else\s*$"
                          r"|^\s*$")


def main_hop_per_item_hits(version: Version) -> dict[int, list[int]]:
    hits = version.memo.get("main-hop-per-item")
    if hits is None:
        if "MainActor" not in _version_raw(version):
            version.memo["main-hop-per-item"] = {}
            return {}
        text = observation_text(version)
        code, hits = text.code, {}
        for match in LOOP_HOP.finditer(code):
            for brace in enclosing_braces(code, match.start()):
                head = block_head(code, brace).strip()
                if LOOP_HEAD.search(head):
                    hits.setdefault(text.line(match.start()), [text.line(brace) + 1])
                    break
                if not CONTROL_HEAD.search(head):
                    break  # a closure, a function or a type: the hop does not run once per item of an outer loop
        version.memo["main-hop-per-item"] = hits
    return hits


def main_hop_per_item(version: Version, index: int) -> tuple[bool, list[int]]:
    context = main_hop_per_item_hits(version).get(index)
    return (context is not None, context or [])


def warning_rule(matcher: Matcher) -> Callable[[list[FileChange], collections.Counter], list[Added]]:
    """MATCHER's new debt as warnings (WarnHit, defined with the blocking rules): a rule too often right to refuse."""
    find = matcher_rule(matcher)

    def warn(changes: list[FileChange], moved: collections.Counter) -> list[Added]:
        return [WarnHit(h.path, h.number, h.text) for h in find(changes, moved)]
    warn._fast_tree_ok = getattr(find, "_fast_tree_ok", False)  # type: ignore[attr-defined]
    return warn


PERF_RULES = (
    Rule("quiet-write", "A write to an observed stored collection that may change nothing (`removeValue(forKey:)`, "
         "`[key] = nil`, `removeAll(where:)`, `remove(_:)`, `x = x.filter { }` with no read of it first)",
         "Observation notifies on the write, not on a change: removing an absent key re-runs every observer that read "
         "the collection (CloudFrontedChats.gone's `fronts.removeValue(forKey:)` for a tab that fronted nothing: 13% "
         "of a busy main thread at 1,200 workspaces, every closed tab re-ran every sidebar row)",
         "read first and write only on a change: `if fronts[tab] != nil { fronts[tab] = nil }`, `guard let old = "
         "fronts[tab] else { return }`, `let kept = xs.filter { }; if kept.count != xs.count { xs = kept }`; or keep "
         "the collection `@ObservationIgnored` and observe a per-key cell (CmuxNextCompat `ObservedMap`) or a revision",
         "// quiet-write-allow: <why this write always changes the value>",
         matcher_rule(Matcher(QUIET_WRITE_LINE, QUIET_WRITE_ALLOW, quiet_observed_write, hits_for=quiet_write_hits))),
    Rule("observable-generic", "An `@Observable` class generic by itself or by context (nested in a generic type, an "
         "extension of one or a generic function)",
         "every access to an observed property of a generic class makes its key path at run time "
         "(`swift_getKeyPath`), not once: ObservedMap, read per sidebar row, cost 10% of a busy main thread at 1,200 "
         "workspaces",
         "make the observed class non-generic (a concrete class per use, or type-erased storage such as `AnyHashable` "
         "keys behind a generic wrapper that is not `@Observable`), or keep the generic state `@ObservationIgnored` "
         "and observe a non-generic revision or cell",
         "// observable-generic-allow: <why no reader of it runs per item or per frame>",
         matcher_rule(Matcher(CLASS_DECL, OBSERVABLE_GENERIC_ALLOW, generic_observable, precheck=lambda raw: "@Observable" in raw)),
         scope=(SOURCES,)),
    Rule("per-call-formatter", "A formatter (`DateFormatter()`, `ISO8601DateFormatter()`, `NumberFormatter()`, "
         "`RelativeDateTimeFormatter()`, ...) or a regex from a fixed pattern made inside a function body",
         "its init loads locale data or compiles the pattern on every call: a date formatter per Home row, per palette "
         "item or per sidebar row runs that work per item per pass (the 1,200-workspace profile, 2026-12-03)",
         "a Foundation format style, which is Sendable and cached by Foundation (`date.formatted(.iso8601)`, "
         "`Date.FormatStyle`, `.relative(presentation:)`, `ByteCountFormatStyle`, `Duration.UnitsFormatStyle`); or "
         "one instance: a `static let` (main actor in a UI target), or a cache keyed by the locale; a regex as a "
         "literal (`/.../`) or a `static let`",
         "// per-call-formatter-allow: <why this runs once (a menu action, an export)>",
         matcher_rule(Matcher(FORMATTER, FORMATTER_ALLOW, per_call_formatter, hits_for=per_call_formatter_hits))),
    Rule("hot-path-ffi", "A JSON coder or an FFI rules call (`*FFI.call`, `*Rules.call`, `WindowRules().x`) in a "
         "`// perf-hot:` function or a list row view",
         "a JSON encode, an FFI call and a JSON decode per call cost microseconds each and allocate: `isNewTabPage` did "
         "that per sidebar row per pass (1.7% of a busy main thread at 1,200 workspaces), and WindowRules.call made a "
         "new encoder and decoder per call",
         "answer it once and keep the answer: a cache keyed by the input (`BrowserNewTabPage.answers`), a value computed "
         "when the item changes, or a Swift port of the rule for the hot reader; coders as `static let`",
         "// hot-path-ffi-allow: <why this call is not per item or per frame>",
         matcher_rule(Matcher(HOT_FFI, HOT_FFI_ALLOW, hot_path_ffi, precheck=lambda raw: "Encoder" in raw or "Decoder" in raw or "FFI" in raw or "Rules" in raw))),
    Rule("store-scan", "A find by id over every workspace or tab of the store (`store.workspaces.first { $0.id == x }`, "
         "`allWorkspaces.first(where:)`, `workspaces.flatMap(\\.screens)...first`) where the store has an index",
         "a find that walks the session costs O(session) each time it runs; per sidebar row or per tab title that is "
         "O(session^2) per pass (the 1,200-workspace profile, 2026-12-03)",
         "ask the index: `store.workspace(id:)`, `workspace(key:)`, `workspace(resourceID:)`, `workspace(holdingTab:)`, "
         "`workspace(holding:)`, `tab(id:)`, `screen(id:)`, `pane(holding:)`, `location(of:)`, "
         "`machines.workspace(id:)`, `topology.workspace(id:)`",
         "// store-scan-allow: <why no index answers this (a position, a field the index does not key)>",
         matcher_rule(Matcher(STORE_SCAN_LINE, STORE_SCAN_ALLOW, store_scan, hits_for=store_scan_hits))),
    Rule("item-shared-read", "A read of a value every item shares (a settings `snapshot`, `windows.active`, a whole "
         "registry's `.value.<call>`, the session's `workspaces`) in an `ObservedItems` / `ObservedItemsFeed` item "
         "closure",
         "a per-item observation that reads a shared value wakes for every write to it, so one write re-runs every "
         "item: at 1,200 workspaces a settings write, a window switch or a registry change mapped every row again "
         "(the 2026-12-03 profile: a per-workspace reader read the whole settings snapshot)",
         "read the shared value once in the list owner (or in its own `ObservationStream`) and pass it in; read the "
         "per-key form (`registry.owner(ofWorkspace:)`, an `ObservedMap` key, one settings leaf) in the item closure",
         "// item-shared-read-allow: <why a write to it must re-run every item>",
         matcher_rule(Matcher(SHARED_LINE, ITEM_SHARED_ALLOW, item_shared_read, hits_for=item_shared_read_hits))),
    Rule("nested-tracking", "An observation tracking armed inside another one's closure (an `ObservationStream`, "
         "`withObservationTracking` or `track(shape:)` in a tracked closure, or a call there to a function of the same "
         "file that arms one)",
         "Observation merges the inner access list into the outer one by copying it: a tracked build that tracks each "
         "item it rebuilds costs O(rebuilt x read), and the outer tracking wakes on every field the inner ones read (the "
         "control snapshot's per-workspace titles: 4% of a busy main thread at 1,200 workspaces)",
         "build the inner values before the outer tracking (or after it, in the deferred work) and pass them in; the "
         "outer closure reads only what it shows; per-item trackings live in `ObservedItems`, not inside a list's "
         "tracking",
         "// nested-tracking-allow: <why the inner tracking reads nothing the outer one reads>",
         matcher_rule(Matcher(NESTED_TRACKING_LINE, NESTED_TRACKING_ALLOW, nested_tracking, hits_for=nested_tracking_hits))),
    # A warning, not a refusal: of the 5 hits in the tree on 2026-12-03, 2 loop over a list that does not grow with the
    # session (the machines, the pages open at quit); a lexical rule cannot tell such a list from the workspaces.
    Rule("main-hop-per-item", "A main-actor hop (`Task { @MainActor in`, `MainActor.run`) in the body of a `for` loop or "
         "a `.forEach` closure (warning only)",
         "one hop per item queues N main-actor turns for one change: 1,200 tasks for one shared write that staled 1,200 "
         "cache entries (the control snapshot publisher, 2026-12-03), each a main-thread turn outside the scheduler's "
         "budget",
         "collect the items and hop once (`Task { @MainActor in for item in items { ... } }`, or one "
         "`FrameBatchQueue.enqueue`); a callback that may fire per item coalesces with a flag "
         "(`guard !hopQueued.exchange(true, ...) else { return }`, ControlWorkspaceInfoCache.scheduleStale)",
         "// main-hop-per-item-allow: <what bounds the loop (a fixed list of a few)>",
         warning_rule(Matcher(LOOP_HOP, MAIN_HOP_LOOP_ALLOW, main_hop_per_item, hits_for=main_hop_per_item_hits))),
)
RULES += PERF_RULES


# ---------------------------------------------------------------- main-blocking / thread-doc (PL-blocking)
# plans/cmux-next/threading-model.md: the main thread never blocks (Chrome's ScopedBlockingCall). The runtime
# detector (CmuxNextCompat/Threading) is the real guard; these rules are the early warning on what a push adds.
# They judge only the lines the push changed (no whole-file context scan), so the gate stays fast.
# The block owns its lines from here to `RULES += BLOCKING_RULES`; other rules go above it.
THREADING_DOC = "plans/cmux-next/threading-model.md"
THREADING_DOC_SECTION = "## Registered threads and queues"
PACKAGE_MANIFEST = "Packages/macOS/CmuxNext/Package.swift"
# The seams themselves (and Mutex, which reports contended waits) wrap the raw primitives on purpose.
BLOCKING_SEAMS = (SOURCES + "CmuxNextCompat/Threading/", SOURCES + "CmuxNextCompat/Mutex.swift")
BLOCKING_ALLOW = re.compile(r"//\s*blocking-allow:\s*\S")
MAIN_ACTOR_URL_ALLOW = re.compile(r"//\s*main-actor-url-allow:\s*\S")
FILE_OPS = (r"fileExists|isReadableFile|isWritableFile|isExecutableFile|createDirectory|removeItem|contentsOfDirectory|"
            r"subpathsOfDirectory|enumerator|createFile|contents|contentsEqual|attributesOfItem|attributesOfFileSystem|"
            r"setAttributes|moveItem|copyItem|linkItem|replaceItemAt|destinationOfSymbolicLink|createSymbolicLink|"
            r"trashItem|url")
# Raw blocking primitives: each has a checked seam in CmuxNextCompat/Threading. A `.wait(` preceded by `await`
# in its statement is an async wait (Backoff.wait, a continuation), never a blocking one: see blocking_match.
RAW_BLOCKING = re.compile(
    r"\bData\(contentsOf:|\bString\(contentsOf(File)?:|\bNS(Data|String|Dictionary|Array|Image)\(contentsOf(File|URL)?:"
    r"|\bFileManager\.default\.(" + FILE_OPS + r")\("
    r"|\.write\(to:|\.waitUntilExit\(\)|\.readDataToEndOfFile\(\)|\.readToEnd\(\)|\.availableData\b|\.readData\(ofLength:"
    r"|\.resourceValues\(forKeys:|\bxpc_connection_send_message_with_reply_sync\(|\bposix_spawnp?\(|(?<![\w.])fork\(\)"
    r"|(?P<wait>(?<=[\w)\]])\.wait\((timeout:|wallTimeout:|until:)?[^)]*\))"
    r"|\.sync\s*(\{|\(execute:)")
# The checked seams: fine off the main thread, a violation on it.
SEAM_BLOCKING = re.compile(
    r"\bFileManager\.checked\.|\bblockingContentsOf(File)?:|\.blockingResourceValues\(|\.blocking(ReadToEnd|Read|Write|"
    r"AvailableData|ReadDataToEndOfFile|Wait|WaitUntilExit|Sync|Run)\b|\bblocking(Read|Recv|Write|Send|XPCSendWithReply|"
    r"PosixSpawn)\(")
# Never on any thread of the app: a main-queue sync hop deadlocks from main and stalls it from elsewhere; a
# sleep holds a thread to wait for time.
ALWAYS_BLOCKING = re.compile(r"DispatchQueue\.main\.sync\b|\bThread\.sleep\b|(?<![\w.])(usleep|nanosleep)\(")
# A new thread or queue. `extension Thread {` and a type annotation are not one.
# `Thread {` counts only where a value starts (after `=`, `(`, `,`, `return`, or as a statement), so a superclass,
# a return type or a type annotation (`class W: Thread {`, `-> Thread {`, `var t: Thread {`) is not one.
THREAD_CREATE = re.compile(r"\bDispatchQueue\(\s*label:|(?:^\s*|[=(,]\s*|\breturn\s+)Thread\s*(\{|\(block:|\(target:)"
                           r"|\bThread\.detachNewThread\b|\bOperationQueue\(\)|\bpthread_create\(|\bDispatchSerialQueue\("
                           r"|\bDispatchWorkloop\(")
THREAD_NAME = re.compile(r'(\.name\s*=|label:)\s*(?P<literal>"((?:\\.|[^"\\])*)")?')
ALLOWANCE_DECL = re.compile(r"\bstatic\s+let\s+(\w+)\s*=\s*BlockingAllowance\(")
THREAD_BINDING = re.compile(r"\b(?:let|var)\s+(\w+)\s*(?::\s*\w+\s*)?=\s*(?:Thread\b|OperationQueue\(\))")
THREAD_NAME_WINDOW = 80  # lines after `let thread = Thread {` that its `thread.name = "..."` may follow
AWAIT = re.compile(r"\bawait\b")
STATEMENT_START = re.compile(r"[;{}]")
# How a block's header (its opener line, joined with the lines of a header split over several lines) decides
# where the block's body runs. MAIN: openers that run their body on the main thread. DECLARATION: a function,
# initializer, subscript or accessor body (the body runs where its declaration's isolation says), or a type
# body. CONTROL: control flow, which runs inline. Any other `{` is a closure: it may run later or on another
# thread, so main-blocking does not judge its body (the runtime detector does).
MAIN_OPENER = re.compile(r"\bDispatchQueue\.main\.(async|sync)\s*(\(execute:)?\s*\{|\bMainActor\.run\s*(\([^{]*\))?\s*\{"
                         r"|\bTask\s*(\([^{]*\))?\s*\{\s*@MainActor\b")
DECLARATION_OPENER = re.compile(r"^\s*(@[\w.]+(\([^)]*\))?\s+|(public|package|internal|private|fileprivate|open|final|"
                                r"static|class|override|mutating|nonmutating|nonisolated|isolated|convenience|required|"
                                r"lazy|dynamic|indirect|distributed)\s+)*"
                                r"(func|init[?!]?|deinit|subscript|get|set|willSet|didSet|_read|_modify|class|struct|enum|"
                                r"actor|extension|protocol)\b"
                                r"|^\s*(@[\w.]+(\([^)]*\))?\s+|(public|package|internal|private|fileprivate|open|"
                                r"static|class|override|nonisolated|lazy)\s+)*var\s+\w+\s*:[^=]*\{\s*$")
CONTROL_OPENER = re.compile(r"^\s*(\}\s*)?(if|else|guard|for|while|repeat|switch|case|default|do|catch|defer)\b|^\s*\{\s*$")
# A line that ends a statement (the header of the next block starts after it).
STATEMENT_END = re.compile(r"[{};]\s*$|^\s*$|^\s*(//|\*|/\*|@\w)")
HEADER_LINES = 12  # the most lines one block header (a long function signature or condition) is read across
# The loaded helper module (the same for every commit); shared by every run.
BLOCKING_CONTEXT: dict[str, object] = {}
# The judged head's threading doc, package manifest and UI targets, one copy per thread: measure() loads them and
# its rules read them on the same thread, and check_own measures a merge's ranges at once on several threads, so a
# shared copy let one range judge thread-doc by another range's doc (#30169: a listed thread refused, 1 run in 6).
RUN_CONTEXT = threading.local()


def run_context() -> dict[str, object]:
    """This thread's head context (load_blocking_context fills it before the rules run)."""
    context = getattr(RUN_CONTEXT, "values", None)
    if context is None:
        context = RUN_CONTEXT.values = {}
    return context


class Prefiltered:
    """PATTERN behind one literal-keyword search: most lines hold none of KEYS, and that search costs a tenth of
    the full alternation."""

    def __init__(self, pattern: re.Pattern, keys: tuple[str, ...]) -> None:
        self.pattern = pattern
        self.keys = re.compile("|".join(re.escape(key) for key in keys))
        # blocking_match's answer per code text: three rules ask about the same changed lines.
        self.answers: dict[str, bool] = {}

    def search(self, text: str):
        return self.pattern.search(text) if self.keys.search(text) else None


BLOCKING_KEYS = ("contentsOf", "FileManager", ".wait(", "waitUntilExit", ".sync", "readToEnd", "availableData", "readData",
                 "esourceValues", "xpc_", "blocking", "write(to:", "posix_spawn", "fork(")
RAW_SCAN = Prefiltered(RAW_BLOCKING, BLOCKING_KEYS)
MAIN_SCAN = Prefiltered(re.compile(RAW_BLOCKING.pattern + "|" + SEAM_BLOCKING.pattern), BLOCKING_KEYS)
ALWAYS_SCAN = Prefiltered(ALWAYS_BLOCKING, ("main.sync", "sleep"))
THREAD_SCAN = Prefiltered(re.compile(THREAD_CREATE.pattern + "|" + ALLOWANCE_DECL.pattern),
                          ("Thread", "Queue", "pthread_", "Workloop", "BlockingAllowance"))


def blocking_match(scan: Prefiltered, code: str) -> bool:
    """Whether CODE holds a blocking call SCAN names. A `.wait(` whose statement has an `await` before it is an
    async wait (`try await backoff.wait(owner:)`), not a blocking one."""
    answer = scan.answers.get(code)
    if answer is None:
        answer = scan.answers[code] = _blocking_match(scan, code)
    return answer


def _blocking_match(scan: Prefiltered, code: str) -> bool:
    match = scan.search(code)
    while match is not None:
        if match.groupdict().get("wait") is None:
            return True
        before = code[:match.start()]
        statement = before[max((m.end() for m in STATEMENT_START.finditer(before)), default=0):]
        if not AWAIT.search(statement):
            return True
        match = scan.pattern.search(code, match.end())
    return False


def main_actor_scope():
    """check-main-actor-work.py next to this file (the hook copies it): its lexical main-actor scopes."""
    if "scope" not in BLOCKING_CONTEXT:
        spec = importlib.util.spec_from_file_location("cmux_next_main_actor_scope", HERE / "check-main-actor-work.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        BLOCKING_CONTEXT["scope"] = module
    return BLOCKING_CONTEXT["scope"]


def ui_targets() -> set[str]:
    """The targets HEAD's manifest builds with `uiSwiftSettings` (main-actor by default), as check-concurrency.sh
    reads them (swift_scope.package_targets: each target from its own call, so a target with no swiftSettings
    never takes the next target's); test targets are left out."""
    context = run_context()
    if "ui_targets" not in context:
        manifest = context.get("manifest")
        targets = swift_scope.package_targets(manifest if isinstance(manifest, str) else "")
        context["ui_targets"] = {target.name for target in targets if target.main and target.path.startswith("Sources/")}
    return context["ui_targets"]


def block_header(lines: list[str], number: int, code: str) -> str:
    """The whole header of the block that opens on 1-based line NUMBER (whose code up to its `{` is CODE): the
    lines back to the previous statement's end, joined, so `func f(\n a: A\n) async throws {` and
    `if a,\n b {` read as one header."""
    parts = [code]
    j = number - 2
    while j >= 0 and number - 1 - j <= HEADER_LINES:
        text = code_of(lines[j])
        if STATEMENT_END.search(text):
            break
        parts.insert(0, text)
        j -= 1
    return " ".join(part.strip() for part in parts)


def runs_on_main(version: Version, index: int) -> bool:
    """Whether VERSION's line INDEX runs on the main thread for sure: inside an opener that runs on main
    (`DispatchQueue.main.async {`, `MainActor.run {`, `Task { @MainActor in`), or main-actor code (a
    uiSwiftSettings target's default or `@MainActor`, minus nonisolated / @concurrent / actor / Task.detached
    scopes, as check-main-actor-work.py reads them) directly in a function body. Inside any other closure it is
    not judged: such a body may run later or elsewhere."""
    answers = version.memo.setdefault("runs_on_main", {})
    if index not in answers:
        answers[index] = _runs_on_main(version, index)
    return answers[index]


def _runs_on_main(version: Version, index: int) -> bool:
    if "main_lines" not in version.memo:
        module = version.path[len(SOURCES):].split("/", 1)[0] if version.path.startswith(SOURCES) else ""
        version.memo["main_lines"] = main_actor_scope().main_actor_lines(version.lines, module in ui_targets())
    main_lines = version.memo["main_lines"]
    declared_main = index < len(main_lines) and main_lines[index]
    code = code_of(version.lines[index])
    match = MAIN_SCAN.search(code)
    prefix = code[:match.start()] if match else ""
    for opener, number in enclosing_openers(version.lines, index, OPENER_STOP, prefix):
        header = block_header(version.lines, number, opener) if number - 1 != index else opener
        # The whole opener line: `Task { @MainActor in` names its isolation after the `{`.
        if MAIN_OPENER.search(opener) or MAIN_OPENER.search(code_of(version.lines[number - 1])):
            return True
        if DECLARATION_OPENER.search(header):
            return declared_main
        if CONTROL_OPENER.search(header):
            continue
        return False  # inside a closure
    return declared_main


# Where the walk out of the blocks stops: an opener line that names a declaration (a function or type body).
# A function whose signature spans lines opens on a `) {` line, so the walk passes it and stops at its type.
OPENER_STOP = re.compile(r"\b(func|init|deinit|subscript|class|struct|enum|actor|extension|protocol)\b")


ASYNC_DECLARATION = re.compile(r"\bfunc\b[^{]*\)\s*(async|async\s+throws|async\s+throws\([^)]*\)|async\s+rethrows)\b")
CALLER_ISOLATION_OPT_OUT = re.compile(r"@concurrent\b|\bnonisolated\b(?!\s*\(unsafe\))|@MainActor\b|\bactor\b")
ACTOR_DECLARATION = re.compile(r"(^|\s)(distributed\s+)?actor\s+\w+")


def may_run_on_main(version: Version, index: int) -> bool:
    """Whether VERSION's line INDEX sits directly in a non-`@concurrent` async function of a target that is not
    main-actor by default, outside an actor. Under NonisolatedNonsendingByDefault such a function runs on its
    caller's executor, so a main-actor caller runs it on main (AsyncProcess.run's spawn stalled screen.close
    807 ms, 2026-10-24). PL-qos proposal; a warning, never a refusal (30 such sites on the tip, 2026-10-24)."""
    module = version.path[len(SOURCES):].split("/", 1)[0] if version.path.startswith(SOURCES) else ""
    if module in ui_targets():
        return False
    code = code_of(version.lines[index])
    match = MAIN_SCAN.search(code)
    prefix = code[:match.start()] if match else ""
    openers = enclosing_openers(version.lines, index, OPENER_STOP, prefix)
    for position, (opener, number) in enumerate(openers):
        header = block_header(version.lines, number, opener) if number - 1 != index else opener
        if DECLARATION_OPENER.search(header):
            if not ASYNC_DECLARATION.search(header) or CALLER_ISOLATION_OPT_OUT.search(header):
                return False
            outer = enclosing_openers(version.lines, number - 1, ACTOR_DECLARATION)
            return not any(ACTOR_DECLARATION.search(o) for o, _ in outer)
        if not CONTROL_OPENER.search(header):
            return False  # a closure: may run anywhere
    return False


@dataclass
class WarnHit(Added):
    """A hit that check() reports as a warning, never a refusal."""
    warn: bool = True


def changed_debt(changes: list[FileChange], judge: Callable[[Version, int, str], bool]) -> list[Added]:
    """New debt among the lines the push changed, as matcher_rule counts it (a per-file count ratchet with moves),
    without matcher_rule's scan of unchanged lines: JUDGE(version, 0-based line, code) decides a changed line."""
    def debt(version: Version, changed: list[Added]) -> list[Added]:
        out = []
        for line in changed:
            index = line.number - 1
            if index < len(version.lines) and escaped(version.lines, index, BLOCKING_ALLOW):
                continue
            if judge(version, index, code_of(line.text)):
                out.append(line)
        return out
    return resolve([(debt(*blocking_sides(c)[0]), debt(*blocking_sides(c)[1])) for c in changes])


def blocking_sides(change: FileChange) -> tuple[tuple[Version, list[Added]], tuple[Version, list[Added]]]:
    """CHANGE's head and base Versions, made once per push for the blocking rules: `FileChange.head` makes a new
    Version per read, and the three rules would each redo the file's main-actor scope walk and each line's
    walk out of its blocks (memoized on the Version)."""
    if "blocking_sides" not in change.memo:
        change.memo["blocking_sides"] = ((change.head, change.added), (change.base, change.removed))
    return change.memo["blocking_sides"]


def outside_seams(changes: list[FileChange]) -> list[FileChange]:
    return [c for c in changes if not c.path.startswith(BLOCKING_SEAMS)]


def blocking_on_main(changes: list[FileChange], moved: collections.Counter) -> list[Added]:
    """Added lines that block on the main thread: a blocking call (raw or seam) that surely runs on main
    (runs_on_main), and a main-queue sync hop or a sleep anywhere."""
    def judge(version: Version, index: int, code: str) -> bool:
        if ALWAYS_SCAN.search(code):
            return True
        return blocking_match(MAIN_SCAN, code) and index < len(version.lines) and runs_on_main(version, index)
    return changed_debt(outside_seams(changes), judge)


URL_APPEND = re.compile(r"\.(?:appendingPathComponent\s*\(|appending\s*\(\s*path\s*:)")
URL_HINT = re.compile(r"(?:^|,)\s*(?:isDirectory\s*:|directoryHint\s*:\s*\.(?:isDirectory|notDirectory|inferFromPath)\b)")


def main_actor_url_append(changes: list[FileChange], moved: collections.Counter) -> list[Added]:
    """Ratchet URL joins whose call spans changed, including a removed hint on a continuation line.

    Mask literals/comments with the shared lexer, then judge each call separately. A hint in a nested
    argument or a later chained call does not cover this call. Scan each version's isolation once.
    Synchronous nonisolated helpers still need caller review: lexical isolation is not an executor hop.
    """
    def debt(version: Version, changed: list[Added]) -> list[Added]:
        if not changed or not any("appending" in line for line in version.lines):
            return []
        text = observation_text(version)
        main = main_actor_scope().main_actor_lines(version.lines, version.main_default)
        touched = {line.number - 1 for line in changed}
        out = []
        for call in URL_APPEND.finditer(text.code):
            start = text.line(call.start())
            if not main[start] or escaped(version.lines, start, MAIN_ACTOR_URL_ALLOW):
                continue
            opening = text.code.index("(", call.start())
            closing = matching(text.code, opening)
            stop = text.line(min(closing, len(text.code) - 1))
            if not any(line in touched for line in range(start, stop + 1)):
                continue
            # Keep only top-level arguments: a nested call's directory hint is not this call's hint.
            arguments, at = [], opening + 1
            while at < closing:
                if text.code[at] in "([{":
                    at = matching(text.code, at) + 1
                    arguments.append("_")
                else:
                    arguments.append(text.code[at])
                    at += 1
            if not URL_HINT.search("".join(arguments)):
                out.append(Added(version.path, start + 1, version.lines[start]))
        return out
    return resolve([(debt(*blocking_sides(c)[0]), debt(*blocking_sides(c)[1])) for c in changes])


def maybe_blocking_on_main(changes: list[FileChange], moved: collections.Counter) -> list[Added]:
    """Added blocking calls (raw or seam) that may run on main through a caller-isolated async function
    (may_run_on_main): warnings only."""
    def judge(version: Version, index: int, code: str) -> bool:
        return (index < len(version.lines) and blocking_match(MAIN_SCAN, code) and not runs_on_main(version, index)
                and may_run_on_main(version, index))
    return [WarnHit(h.path, h.number, h.text) for h in changed_debt(outside_seams(changes), judge)]


def raw_blocking(changes: list[FileChange], moved: collections.Counter) -> list[Added]:
    """Added raw blocking primitives that main-blocking does not report (off the main thread, or in a closure)."""
    def judge(version: Version, index: int, code: str) -> bool:
        return (blocking_match(RAW_SCAN, code) and not ALWAYS_SCAN.search(code)
                and not (index < len(version.lines) and runs_on_main(version, index)))
    return changed_debt(outside_seams(changes), judge)


def doc_labels(doc: str) -> list[re.Pattern]:
    """The thread and queue labels the threading doc's "Registered threads and queues" section lists in
    backticks, each `<x>` inside a label a wildcard (a token that is only a placeholder lists nothing)."""
    start = doc.find(THREADING_DOC_SECTION)
    if start < 0:
        raise RuntimeError(f"{THREADING_DOC} has no \"{THREADING_DOC_SECTION[3:]}\" section")
    end = doc.find("\n## ", start + len(THREADING_DOC_SECTION))
    section = doc[start:end if end >= 0 else len(doc)]
    patterns = []
    for token in re.findall(r"`([^`\n]+)`", section):
        literal = re.sub(r"<[^>]*>", "", token)
        if len(literal.strip(" .-_")) < 3:
            continue  # `<x>`, `<pid>`: a placeholder, not a label
        patterns.append(re.compile("^" + ".+".join(re.escape(part) for part in re.split(r"<[^>]*>", token)) + "$"))
    return patterns


def label_listed(label: str, patterns: list[re.Pattern]) -> bool:
    text = re.sub(r"\\\([^)]*\)", "x", label)  # a string interpolation stands for any text
    return any(p.match(text) for p in patterns)


def undocumented_threads(changes: list[FileChange], moved: collections.Counter) -> list[Added]:
    """Added threads, queues and BlockingAllowance reasons that plans/cmux-next/threading-model.md does not list.
    A thread or queue whose label is not a string literal (a variable) is not judged."""
    listed: dict[str, object] = {}

    def doc() -> dict[str, object]:
        """The doc's labels and allowances, read when a push adds a thread, queue or allowance to judge."""
        if not listed:
            text = run_context().get("threading_doc")
            if not isinstance(text, str):
                raise RuntimeError(f"{THREADING_DOC} could not be read at the pushed head")
            listed.update(labels=doc_labels(text), allowances=set(re.findall(r"^\|\s*`(\w+)`\s*\|", text, re.M)))
        return listed

    def judge(version: Version, index: int, code: str) -> bool:
        if not THREAD_SCAN.search(code):
            return False
        decl = ALLOWANCE_DECL.search(code)
        if decl:
            return decl.group(1) not in doc()["allowances"]
        # The label on the line, or `<name>.name = ...` on a later line of the same function for
        # `let <name> = Thread {` / `OperationQueue()` (the body of a Thread closure comes before its name).
        bound = THREAD_BINDING.search(code)
        line = version.lines[index] if index < len(version.lines) else code  # code_of blanks the string literals
        following = version.lines[index + 1:index + 1 + THREAD_NAME_WINDOW] if index < len(version.lines) else []
        for text in [line] + ([t for t in following if re.search(r"\b" + re.escape(bound.group(1)) + r"\.name\s*=", t)]
                              if bound else []):
            named = THREAD_NAME.search(text)
            if named:
                literal = named.group("literal")
                return literal is not None and not label_listed(literal[1:-1], doc()["labels"])
        return True  # an unnamed thread or queue: name it and list it

    return changed_debt(changes, judge)


# main-hop (cmux-ad m35 item 3): one entry point for main-thread work. A direct hop onto the main actor
# (`Task { @MainActor in`, `Task(priority:) { @MainActor in`, `MainActor.run {`) in a uiSwiftSettings target runs
# outside the scheduler's classes and frame budget (plans/cmux-next/main-thread-budget.md): it competes with the
# person's input unseen. A count ratchet per file, as the other line rules: old hops and moved lines never count.
# The scheduler's own entry points (FrameBatchQueue.enqueue, MainDelivery().run, AfterFrameCommit().run,
# MainActorWorkQueue) are not hops. A plain `Task {` that inherits the main actor is not judged (too broad to
# tell from a line); the counts (--main-thread-counts) report it.
MAIN_HOP = re.compile(r"\bTask(?:\.detached)?\s*(?:\([^{}]*\))?\s*\{\s*@MainActor\b|\bMainActor\.run\b")
MAIN_HOP_ALLOW = re.compile(r"//\s*main-hop-allow:\s*\S")


def in_ui_target(version: Version, index: int) -> tuple[bool, list[int]]:
    """Whether VERSION's file is in a uiSwiftSettings target (main actor by default): main-hop's scope."""
    module = version.path[len(SOURCES):].split("/", 1)[0] if version.path.startswith(SOURCES) else ""
    return module in ui_targets(), []


SCHEDULER_ENTRY = re.compile(r"\.enqueue\s*\{|\.enqueue\(|\bMainDelivery\(\)\.run\b|\bAfterFrameCommit\(\)\.run\b"
                             r"|\bFrameBatchQueue\(|\bMainActorWorkQueue\b")
INHERITED_TASK = re.compile(r"(?<![\w.])Task\s*(?:\([^{}]*\))?\s*\{(?!\s*@MainActor\b)")


def main_thread_counts(repo: Path, rev: str) -> dict[str, object]:
    """The main-thread ratchet's counts at REV (`--main-thread-counts`), per scope (the uiSwiftSettings targets,
    and all of Sources): unescaped direct hops (main-hop's debt), escaped hops, scheduler entry calls, plain
    `Task {` that inherits the caller's actor (not judged), raw blocking calls (raw-blocking and main-blocking's
    raw primitives and sleeps, unescaped), and checked-seam calls; each with its file count. The seams' own files
    are left out of the blocking counts. Comments are dropped; a `/* */` block is read as code."""
    sha = git(repo, "rev-parse", rev).strip()
    paths = [p for p in git(repo, "ls-tree", "-r", "--name-only", sha, "--", SOURCES).splitlines() if p.endswith(".swift")]
    texts = blobs(repo, [(sha, p) for p in paths])
    RUN_CONTEXT.values = {"manifest": blobs(repo, [(sha, PACKAGE_MANIFEST)]).get((sha, PACKAGE_MANIFEST), "")}
    ui = ui_targets()
    keys = ("main_hops", "main_hops_escaped", "scheduler_entries", "inherited_tasks", "raw_blocking", "checked_blocking")
    scopes = {scope: {k: collections.Counter() for k in keys} for scope in ("ui_targets", "all_sources")}
    for path in paths:
        lines = texts.get((sha, path), "").split("\n")
        module = path[len(SOURCES):].split("/", 1)[0]
        seam = path.startswith(BLOCKING_SEAMS)
        for index, line in enumerate(lines):
            code = code_of(line)
            found = []
            if MAIN_HOP.search(code):
                found.append("main_hops_escaped" if escaped(lines, index, MAIN_HOP_ALLOW) else "main_hops")
            if SCHEDULER_ENTRY.search(code):
                found.append("scheduler_entries")
            if INHERITED_TASK.search(code):
                found.append("inherited_tasks")
            if not seam:
                if (blocking_match(RAW_SCAN, code) or ALWAYS_SCAN.search(code)) and not escaped(lines, index, BLOCKING_ALLOW):
                    found.append("raw_blocking")
                if SEAM_BLOCKING.search(code):
                    found.append("checked_blocking")
            for scope in (("ui_targets", "all_sources") if module in ui else ("all_sources",)):
                for key in found:
                    scopes[scope][key][path] += 1
    return {"rev": sha, "ui_target_count": len(ui),
            **{scope: {k: {"lines": sum(c.values()), "files": len(c)} for k, c in counters.items()}
               for scope, counters in scopes.items()}}


def load_blocking_context(texts: dict[tuple[str, str], str], head: str) -> None:
    """Keeps HEAD's threading doc and package manifest for the rules above, in this thread's run context (a
    missing doc fails thread-doc open)."""
    context = RUN_CONTEXT.values = {}
    for key, path in (("threading_doc", THREADING_DOC), ("manifest", PACKAGE_MANIFEST)):
        if (head, path) in texts:
            context[key] = texts[(head, path)]

BLOCKING_RULES = (
    Rule("main-blocking", "A blocking call on the main thread (file I/O, a socket read, a wait, a process wait or a "
         "sync hop directly in main-actor code; `DispatchQueue.main.sync`, `Thread.sleep`, `usleep` anywhere)",
         "the main thread never blocks (plans/cmux-next/threading-model.md, Chrome's ScopedBlockingCall): one disk, "
         "lock or process wait on it drops frames and delays the next input; in Debug the runtime detector reports it",
         "move the work off the main thread (an actor, `Task.detached`, a `nonisolated` async function, the daemon) "
         "and apply its result on main; a wait becomes an `await` or a callback. The checked seams "
         "(`FileManager.checked`, `Data(blockingContentsOf:)`, `.blockingWait()`) are for code that runs off main",
         "// blocking-allow: <why this cannot leave the main thread, and its reviewed allowBlocking reason>",
         blocking_on_main),
    Rule("main-actor-url-append", "A URL append without `directoryHint`/`isDirectory` in main-actor code",
         "Foundation may stat the path to infer whether the appended component is a directory; on a slow or network "
         "volume that synchronous lstat stalls the main actor",
         "move the lookup off the main actor, and use `appending(path: ..., directoryHint: .isDirectory/.notDirectory)` "
         "or `appendingPathComponent(_:isDirectory:)` when a main-actor URL must be built",
         "// main-actor-url-allow: <why this is a non-file URL and cannot probe the filesystem>",
         main_actor_url_append),
    Rule("raw-blocking", "A raw blocking primitive (file read/write, `.write(to:)`, `FileManager.default.<disk op>`, "
         "`.wait()`, `.sync {`, `waitUntilExit()`, `readToEnd()`, sync XPC, `posix_spawn`, `fork()`) instead of its "
         "checked seam",
         "the runtime detector sees only the seams in CmuxNextCompat/Threading: a raw call that later runs on the "
         "main thread blocks it unseen",
         "use the seam: `FileManager.checked.<op>`, `Data(blockingContentsOf:)`, `String(blockingContentsOf:)`, "
         "`url.blockingResourceValues`, `handle.blockingReadToEnd()`, `semaphore.blockingWait()`, "
         "`queue.blockingSync`, `process.blockingWaitUntilExit()`, `blockingRead/Recv/Write/Send`",
         "// blocking-allow: <why the seam does not fit>",
         raw_blocking),
    Rule("maybe-main-blocking", "A blocking call in a caller-isolated async function (warning only)",
         "under NonisolatedNonsendingByDefault a non-@concurrent async function outside an actor runs on its caller's "
         "executor, so a main-actor caller runs the blocking call on main (AsyncProcess.run: 807 ms, 2026-10-24)",
         "mark the function `@concurrent` (or move the work into an actor) so it never runs on the caller's main thread",
         "// blocking-allow: <why every caller is off the main thread>",
         maybe_blocking_on_main),
    Rule("thread-doc", "A new thread, queue or blocking allowance that plans/cmux-next/threading-model.md does not list",
         "every thread and queue has an owner, a QoS, a bound and a back-pressure rule written down, and every "
         "main-thread blocking allowance is reviewed (Chrome's ScopedAllowBlocking friend list)",
         "name the thread or queue and add its label to the doc's \"Registered threads and queues\" (and a table row "
         "for a new kind); add a new BlockingAllowance to \"Reviewed blocking allowances\" in the same push",
         "// blocking-allow: <why this thread needs no entry>",
         undocumented_threads),
    Rule("main-hop", "A direct hop onto the main actor (`Task { @MainActor in`, `MainActor.run {`) in a UI target",
         "work that jumps onto the main actor directly runs outside the scheduler's priority classes and per-frame "
         "budget (plans/cmux-next/main-thread-budget.md): it runs ahead of or between the person's input and frames "
         "and nothing measures it (a root of Cmd-N p95 112-129 ms, cmux-ad m35)",
         "go through the one entry point: a person's action changes the model in its own turn (an `ActionEffect`); "
         "work for the next frame goes to a `FrameBatchQueue` (`enqueue`, a frame queue for what an action caused, "
         "`budgeted: .visible/.automation/.background` on the app's `MainWorkScheduler` for the rest); a callback "
         "on an unknown thread uses `MainDelivery().run`; work after the frame commit uses `AfterFrameCommit().run`; "
         "an async caller that needs a value from main calls an `@MainActor` function with `await`",
         "// main-hop-allow: <why no scheduler path fits and what bounds the hop's work>",
         matcher_rule(Matcher(MAIN_HOP, MAIN_HOP_ALLOW, in_ui_target))),
)
RULES += BLOCKING_RULES
# ---------------------------------------------------------------- end of main-blocking / thread-doc (PL-blocking)


# ---------------------------------------------------------------- diff

def parse_diff(diff: str) -> dict[str, FileChange]:
    """The files of a `-U0 --inter-hunk-context=0` diff run with `--src-prefix=a/ --dst-prefix=b/` (a user's
    diff.noprefix and diff.interHunkContext are ignored). A context line, should one come, is on both sides."""
    changes: dict[str, FileChange] = {}
    current: FileChange | None = None
    number, old_number, pending_new, old_path = 0, 0, False, ""
    for line in diff.split("\n"):
        if line.startswith("diff --git"):
            current = None
        elif line.startswith("--- "):
            pending_new = line == "--- /dev/null"
            old_path = line[6:] if line.startswith("--- a/") else ""
        elif line.startswith("+++ "):
            # A deleted file keeps its old path: its removed lines still make a move elsewhere not new.
            path = line[6:] if line.startswith("+++ b/") else old_path
            current = changes.setdefault(path, FileChange(path, [])) if path else None
            if current is not None:
                current.is_new = pending_new
                current.is_deleted = line == "+++ /dev/null"
        elif line.startswith("@@") and current is not None:
            old = re.search(r"-(\d+)(?:,(\d+))?", line)
            old_number = int(old.group(1)) if old else 0
            old_count = int(old.group(2)) if old and old.group(2) is not None else 1
            match = re.search(r"\+(\d+)(?:,(\d+))?", line)
            number = int(match.group(1)) if match else 0
            count = int(match.group(2)) if match and match.group(2) is not None else 1
            if count == 0:
                current.touched.add(max(number, 1))  # a pure deletion after line `number`
                current.touched.add(number + 1)
            # A side with no lines in this hunk gives context rules nothing to read: mark the unchanged line
            # before and after the hunk on both sides (an empty range starts at the line before it).
            if count == 0 or old_count == 0:
                head_before = number if count == 0 else number - 1
                base_before = old_number if old_count == 0 else old_number - 1
                current.head_anchors.update(n for n in (head_before, head_before + 1 + count) if n >= 1)
                current.base_anchors.update(n for n in (base_before, base_before + 1 + old_count) if n >= 1)
        elif current is not None and line.startswith("+"):
            current.added.append(Added(current.path, number, line[1:]))
            current.touched.add(number)
            number += 1
        elif current is not None and line.startswith("-"):
            current.removed.append(Added(current.path, old_number, line[1:]))
            old_number += 1
        elif current is not None and line.startswith(" "):
            number += 1
            old_number += 1
    return changes


def blobs(repo: Path, specs: list[tuple[str, str]], ids: dict | None = None) -> dict[tuple[str, str], str]:
    """{(rev, path): text} for SPECS in one `git cat-file --batch` (a path missing at its rev is left out); IDS, when
    given, gets each found blob's object id (the lexer cache's key).

    Raises git_batch.GitError when the read fails, so the hook's fail-open warning names it instead of the
    rules judging lines without their file's text.
    """
    oids: dict[str, str] = {}
    texts = git_batch.cat_file(repo, [f"{rev}:{path}" for rev, path in specs], env=git_env(), ids=oids)
    found = {}
    for rev, path in specs:
        blob = texts[f"{rev}:{path}"]
        if blob is not None:
            found[(rev, path)] = blob.decode("utf-8", "replace")
            if ids is not None:
                ids[(rev, path)] = oids[f"{rev}:{path}"]
    return found


def run_both(repo: Path, *commands: list[str]) -> list[str]:
    """Run git COMMANDS at once (each costs a process start on a busy Mac) and return their outputs."""
    procs = [subprocess.Popen(["git", "-C", str(repo), *c], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              stdin=subprocess.DEVNULL, env=git_env())
             for c in commands]
    return [p.communicate()[0].decode("utf-8", "replace") for p in procs]


# ---------------------------------------------------------------- warnings

@dataclass
class PerfHotMarker:
    """One `// perf-hot: <budget> <path-id>` marker and the declaration it marks."""
    line: int  # 1-based line of the marker
    budget: str
    path_id: str
    span: tuple[int, int] | None  # (declaration line, closing line), 1-based; None: it marks no declaration
    declaration: str = ""


def wrapped_declaration(lines: list[str], index: int) -> int | None:
    """The 0-based line where the declaration whose body `{` is on LINES[INDEX] starts, for a wrapped signature.

    Walking up, the signature's lines hold no brace and its parentheses balance out on the `{` line: the first
    line that matches DECL with every `(` it opens closed by the `{` line is the declaration. None when the `{`
    line closes no parenthesis opened above (a statement, not a wrapped signature) or the walk meets a brace.
    """
    head = code_of(lines[index]).split("{", 1)[0]
    unmatched = head.count(")") - head.count("(")
    k = index - 1
    while unmatched > 0 and k >= 0:
        code = code_of(lines[k])
        if "{" in code or "}" in code:
            return None
        unmatched -= code.count("(") - code.count(")")
        if unmatched == 0 and DECL.search(code):
            return k
        k -= 1
    return None


def perf_hot_markers(lines: list[str]) -> list[PerfHotMarker]:
    """Every `// perf-hot:` marker in LINES and the declaration it marks (codebase-health.py reads these too).

    A marker marks a declaration three ways: in the comment block above it (attributes and blank lines may
    sit between), trailing on its line, or trailing on the line with the body's `{` of a wrapped signature.
    """
    markers = []
    for index, line in enumerate(lines):
        match = PERF_HOT.search(line) if "perf-hot" in line else None
        if not match:
            continue
        if COMMENT_LINE.match(line):  # the marker in the comment block above the declaration
            j = index + 1
            while j < len(lines) and (COMMENT_LINE.match(lines[j]) or ATTRIBUTE_LINE.match(lines[j]) or not lines[j].strip()):
                j += 1
            first = j if j < len(lines) and DECL.search(code_of(lines[j])) else None
        elif DECL.search(code_of(line)):  # a trailing marker on the declaration line (adds no line)
            first = index
        else:
            first = wrapped_declaration(lines, index) if "{" in code_of(line) else None
        marker = PerfHotMarker(index + 1, match.group("budget"), match.group("path") or "", None)
        if first is not None:
            marker.span = (first + 1, block_end(lines, first) + 1)
            marker.declaration = code_of(lines[first]).strip()
        markers.append(marker)
    return markers


def block_end(lines: list[str], first: int) -> int:
    """The 0-based line that closes the first `{` block opened on or after LINES[FIRST] (the last line if none)."""
    depth, started, k = 0, False, first
    while k < len(lines):
        for c in code_of(lines[k]):
            if c == "{":
                depth += 1
                started = True
            elif c == "}":
                depth -= 1
        if started and depth <= 0:
            return k
        k += 1
    return len(lines) - 1


def perf_hot_warnings(changes: dict[str, FileChange], benches: dict) -> list[str]:
    out = []
    paths = benches.get("paths", {})
    for path, change in sorted(changes.items()):
        if not path.endswith(".swift"):
            continue
        if not change.has_perf_hot:
            continue
        for marker in perf_hot_markers(change.head_lines):
            if marker.span is None:
                if marker.line in change.touched:
                    out.append(f"{path}:{marker.line}: this `// perf-hot:` marks no declaration, so no edit of the hot "
                               "function warns: put it in the comment block above the declaration, or trailing on the "
                               "line with the body's `{`")
                continue
            first, last = marker.span
            if not any(first <= n <= last for n in change.touched):
                continue
            hot = marker.path_id
            entry = paths.get(hot, {})
            bench = entry.get("bench", "no bench mapped: add the path id to " + BENCHES)
            owner = f"; owner {entry['owner']}" if entry.get("owner") else ""
            out.append(f"{path}:{first}: changes perf-hot `{marker.declaration[:80]}` (budget {marker.budget}, "
                       f"{hot or 'no path id'}{owner}). Run before and after on the fleet, light and STRESS: {bench}")
    for path, change in sorted(changes.items()):
        # Per path id: an edit of a marked declaration line (a parameter, an attribute) keeps its marker.
        gone = marker_ids(r.text for r in change.removed) - marker_ids(a.text for a in change.added)
        for hot, count in sorted(gone.items()):
            out.append(f"{path}: removes a perf-hot marker (`{hot}`{f', {count}x' if count > 1 else ''}): keep it "
                       "unless the path is no longer hot, and say why in the commit")
    return out


def marker_ids(lines) -> collections.Counter:
    """`// perf-hot:` markers in LINES per path id (the budget when a marker has no id)."""
    found = collections.Counter()
    for line in lines:
        match = PERF_HOT.search(line) if "perf-hot" in line else None
        if match:
            found[match.group("path") or match.group("budget")] += 1
    return found


def owner_specs(base: str, head: str) -> list[tuple[str, str]]:
    """The OWNERS.md reads owners_text needs, for the caller's one blobs() batch (no git call of its own)."""
    return [(head, OWNERS), (base, OWNERS), (UPSTREAM, OWNERS)]


def owners_text(texts: dict[tuple[str, str], str], base: str, head: str) -> str | None:
    """OWNERS.md as merged upstream, unless the push itself (BASE..HEAD) edits it. Who holds an area is the merged
    table's answer: 2026-11-27 a lane cut before cmux#60006 dropped `design-*motion*` from Layout motion still sent
    its pushes to the transcript-motion lane, because the hook read the row from the lane's own stale copy. A push
    that rewrites the table means its own rows, so those stand. None: no table anywhere."""
    mine, merged = texts.get((head, OWNERS)), texts.get((UPSTREAM, OWNERS))
    if merged is None or (mine is not None and texts.get((base, OWNERS)) != mine):
        return mine
    return merged


def parse_owners(text: str) -> list[tuple[str, list[str], str, str]]:
    """(area, path globs, owner, doc) from OWNERS.md's table (columns: Area | Paths | Owner | Read first)."""
    rows, header = [], None
    for line in text.splitlines():
        if not line.startswith("|"):
            header = None if not line.strip() else header
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if header is None:
            header = [c.lower() for c in cells]
            continue
        if set(line) <= set("|-: "):
            continue
        if "paths" not in header or len(cells) < len(header):
            continue
        row = dict(zip(header, cells))
        globs = re.findall(r"`([^`]+)`", row.get("paths", ""))
        cell = row.get("read first", "")
        link = re.search(r"\]\(([^)]+)\)", cell)
        if link:  # a Markdown link is relative to OWNERS.md
            target = link.group(1)
            doc_text = target if target.startswith(("http", "/")) else str(Path(OWNERS).parent / target)
        else:
            quoted = re.search(r"`([^`]+)`", cell)
            doc_text = cell.replace("`", "") if quoted else cell
        rows.append((row.get("area", "?"), globs, row.get("owner", "?"), doc_text))
    return rows


def glob_match(path: str, pattern: str) -> bool:
    """PATTERN from OWNERS.md: a trailing `/` is a directory prefix, `**/` is zero or more folders, `**` crosses
    folders, `*` does not."""
    if pattern.endswith("/"):
        return path.startswith(pattern)
    regex = (re.escape(pattern).replace(r"\*\*/", "\1").replace(r"\*\*", "\0").replace(r"\*", "[^/]*")
             .replace("\1", "(?:.*/)?").replace("\0", ".*"))
    return re.fullmatch(regex, path) is not None


def glob_specificity(pattern: str) -> tuple[int, bool]:
    """How narrowly PATTERN names its files: the length of its literal start (before the first `*`), then an
    exact path (no wildcard, no trailing `/`) over a glob or a folder with the same start."""
    star = pattern.find("*")
    return (len(pattern) if star < 0 else star), (star < 0 and not pattern.endswith("/"))


def owner_warnings(files: list[str], owners: list[tuple[str, list[str], str, str]]) -> list[str]:
    """One warning per owned area of FILES. A file belongs to the most specific row whose globs match it
    (glob_specificity of its best glob), so a folder row (`cmux-tui/crates/cmux-tui-core/`) never names a second
    owner for a file a narrower row assigns (`cmux-tui/crates/cmux-tui-core/src/holder_runtime/`); rows tied on the
    same glob both name theirs. A file no row matches names no owner: a new crate has none until a row lists it."""
    out = []
    for area, owner, doc, hit in owner_hits(files, owners):
        more = f" and {len(hit) - 1} more" if len(hit) > 1 else ""
        out.append(f"touches {area} ({hit[0]}{more}): owner {owner}. Read {doc} first; tell the owner what changed.")
    return out


def owner_hits(files: list[str], owners: list[tuple[str, list[str], str, str]]) -> list[tuple[str, str, str, list[str]]]:
    """(area, owner cell, doc, its files) for each owned area of FILES, by owner_warnings' most-specific-row rule."""
    hits: dict[int, list[str]] = collections.defaultdict(list)
    for path in files:
        scored = [(max(glob_specificity(g) for g in globs if glob_match(path, g)), row)
                  for row, (_, globs, _, _) in enumerate(owners) if any(glob_match(path, g) for g in globs)]
        if scored:
            best = max(score for score, _ in scored)
            for score, row in scored:
                if score == best:
                    hits[row].append(path)
    return [(area, owner, doc, hits[row]) for row, (area, _, owner, doc) in enumerate(owners) if hits.get(row)]


def load_owner_live():
    """owner_live.py next to this file: who holds an OWNERS.md area now, and the notice to it."""
    name = "cmux_next_owner_live"
    if name in sys.modules:
        return sys.modules[name]
    spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().parent / "owner_live.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


# A file a base merge carried in is upstream's, not the push's: on 2026-11-25 lane/port-46285 (webviews only) and
# lane/gate-held-token, pushed after a feat-cmux-next merge, sent the live iOS lane "you hold it now" for
# Packages/iOS/CmuxTabsKit, because base..head was diffed as two trees and the base was the old remote head (the
# upstream fetch had not reached the merged commit). The files are those of the push's own commits instead: every
# non-merge commit head has that base, any range the push does not own, or any remote branch lacks, less those
# GitHub committed (a squash merge or web edit landed upstream; a lane's own commit is never committed by GitHub).
GITHUB_COMMITTER = "noreply@github.com"


def owner_route_files(repo: Path, own) -> list[str]:
    """The files the push's own non-merge commits touch (see the note above)."""
    if not own.base:
        return []
    nots = [own.base, *(after for _, after in getattr(own, "before", ()) or ())]
    out = git(repo, "log", "--no-merges", "--format=%x00%ce", "--name-only", own.head, "--not", *nots, "--remotes")
    files: set[str] = set()
    for commit in out.split("\0")[1:]:
        committer, _, names = commit.partition("\n")
        if committer.strip() != GITHUB_COMMITTER:
            files.update(f for f in names.split("\n") if f.strip())
    return sorted(files)


def owner_route(repo: Path, ranges: list, listing=None, coordinator: str | None = None,
                pusher: str | None = None, worked=None) -> list[str]:
    """The push's owned areas, each with the live session that holds it now (owner_live.holder), which gets one
    notice per area and pushed head. LISTING: owner_live.list_sessions() unless given (tests); PUSHER (HOST/NAME):
    owner_live.sender_name() unless a listing is given. The pushing lane that holds an area itself is told nothing.
    Lines for the report; never a refusal, and nothing on CI or without acpmux."""
    live = load_owner_live()
    hits: dict[str, tuple[str, str, list[str], str]] = {}
    area_globs: dict[str, list[str]] = {}
    for own in ranges:
        if not own.head:
            continue
        try:
            owners = parse_owners(owners_text(blobs(repo, owner_specs(own.base, own.head)), own.base, own.head) or "")
            names = owner_route_files(repo, own)
        except (Exception, SystemExit):  # an unreadable head (a range the push could not name) routes nothing
            continue
        for area, cell, doc, files in owner_hits(names, owners):
            prev = hits.get(area)
            hits[area] = (cell, doc, sorted(set(files) | set(prev[2] if prev else [])), own.head)
            area_globs.setdefault(area, next((g for a, g, _, _ in owners if a == area), []))
    if not hits:
        return []
    given = listing is not None
    rows, error = listing if given else live.list_sessions()
    if rows is None:
        return [f"owner: no live holder looked up ({error})"] if error else []
    if pusher is None and not given:
        pusher = live.sender_name()
    try:
        branch = git(repo, "rev-parse", "--abbrev-ref", "HEAD").strip() or None
    except (Exception, SystemExit):
        branch = None
    # Only an `owns=` tag holds an area (owner_live.holder): no commit history is read, no name is matched.
    out = []
    for area, (cell, doc, files, head) in hits.items():
        # A holder the send finds gone (its host shut down while another host still lists it) is skipped and the
        # chain asked again, so the notice reaches the next owner or the coordinator, never the dead letters
        # (owner_live.is_gone, 2026-12-04).
        area_rows, gone = rows, []
        for _ in range(getattr(live, "GONE_TRIES", 1)):
            who, how = live.holder(cell, area_rows, coordinator, area, pusher, branch)
            if not who:
                out.append(f"owner: {area}: {how}{gone_note(gone)}. Tag a holder: "
                           f"`acpmux session tag SESSION owns={live.tag_hint(area, cell)}`.")
                break
            if live.is_self(how):
                out.append(f"owner: {area} is held by {who} ({how}); you hold it, nobody told")
                break
            if live.is_fallback(how, who):
                # No live holder: the pushing lane is the area's owner (Leo: "there are no boundaries"), so the
                # coordinator standing in hears nothing (the 2026-12-03 cmux34/fix-red-compile-verify-1203 sidebar flood).
                out.append(f"owner: {area} has no live holder ({how}){gone_note(gone)}; you own this push, nobody told")
                break
            text = live.notice(area, cell, files, head, branch, doc)
            # A holder hears of each branch once a UTC day, not each pushed head: on 2026-11-24 one branch's rebases
            # sent its holder seven notices in 35 s and 20 branches sent 30. The notice names the branch, so the later
            # heads are a `git log` away. A detached push (no branch) keys on its head.
            day = time.strftime("day %Y-%m-%d", time.gmtime())
            key = f"{branch} {day}" if branch and branch != "HEAD" else head
            failed = live.notify(who, area, key, text)
            if failed and getattr(live, "is_gone", lambda _: False)(failed):
                gone.append(who)
                area_rows = live.drop_gone(area_rows, who)
                continue
            out.append(f"owner: {area} is held by {who} ({how}){gone_note(gone)}; "
                       + (f"not told: {failed}" if failed else "told of this push"))
            break
        else:
            out.append(f"owner: {area}: not told: every holder asked was gone{gone_note(gone)}")
    return out


def gone_note(gone: list[str]) -> str:
    """The holders owner_route skipped because their send said they were not there."""
    return f" (skipped gone: {', '.join(gone)})" if gone else ""


# ---------------------------------------------------------------- run

def check_failure(name: str, error: Exception) -> str:
    """The warning for a rule or warning check NAME that raised: the error and where it raised."""
    frames = traceback.extract_tb(error.__traceback__)
    where = f" at {Path(frames[-1].filename).name}:{frames[-1].lineno}" if frames else ""
    return (f"{name} failed ({type(error).__name__}: {error}{where}), so it was not applied to this push "
            "(fail open); the other rules were. Tell the Performance Lead (PL-guardrails) with this line.")


def check(repo: Path, base: str, head: str) -> tuple[list[tuple[Rule, list[Added]]], list[tuple[str, str]]]:
    """(refusals [(rule, hits)], warnings [(kind, text)]) for what HEAD adds over BASE."""
    return excepted(repo, head, *settle(*measure(repo, base, head)))


# Dated, reviewed exceptions for a fact rule's hit on one file (a new App file that is not a move), read from HEAD
# so CI judges the same file the push carries. An entry {"date", "rule", "path", "why", "author", "owner",
# "receipt": "Review (<reviewer>): SHIP at <40-hex sha>", "expiry"} turns that rule's hits on PATH into a warning
# until EXPIRY. Only EXCEPTABLE rules take one; the receipt's reviewer is not the author (arch-ratchet's escape).
EXCEPTIONS = "plans/cmux-next/guardrail-exceptions.json"
EXCEPTABLE = {"app-size", "app-type"}
RECEIPT = re.compile(r"Review \((?P<who>[^()]+)\): SHIP at (?P<sha>[0-9a-f]{40})")
ISO_DATE = re.compile(r"\d{4}-\d{2}-\d{2}")


def exception_valid(entry: dict, today: str) -> bool:
    """Whether ENTRY is a complete, independent, unexpired exception for an EXCEPTABLE rule on TODAY."""
    if not isinstance(entry, dict) or entry.get("rule") not in EXCEPTABLE:
        return False
    if not all(isinstance(entry.get(k), str) and entry[k].strip() for k in ("path", "why", "author", "owner")):
        return False
    found = RECEIPT.fullmatch(str(entry.get("receipt") or "").strip())
    if not found or found.group("who").strip().casefold() == entry["author"].strip().casefold():
        return False
    import datetime
    try:  # real calendar dates: 2026-02-31 or 2026-00-00 allows nothing
        date, expiry = (datetime.date.fromisoformat(str(entry.get(k) or "")) for k in ("date", "expiry"))
        now = datetime.date.fromisoformat(today)
    except ValueError:
        return False
    return bool(ISO_DATE.fullmatch(str(entry["date"])) and ISO_DATE.fullmatch(str(entry["expiry"]))) and date <= now <= expiry


def excepted(repo: Path, head: str, refusals, warnings, today: str | None = None):
    """REFUSALS less the hits an EXCEPTIONS entry at HEAD covers (those become warnings), and WARNINGS."""
    import datetime
    # Read only when a hit could be excused: a push with no such refusal starts no extra git process (the
    # guardrails' cost is git process starts, WarningTests.test_a_typical_push_runs_git_a_fixed_number_of_times).
    if not any(rule.id in EXCEPTABLE for rule, _ in refusals):
        return refusals, warnings
    today = today or datetime.date.today().isoformat()
    text = git(repo, "show", f"{head}:{EXCEPTIONS}", check=False)
    try:
        entries = json.loads(text).get("exceptions", []) if text.strip() else []
    except (ValueError, AttributeError):
        return refusals, warnings + [("guardrails", f"{EXCEPTIONS} is not valid JSON; no exception applied")]
    allowed = {(e["rule"], e["path"]) for e in entries if exception_valid(e, today)}
    if not allowed:
        return refusals, warnings
    kept, warnings = [], list(warnings)
    for rule, hits in refusals:
        own = [h for h in hits if (rule.id, h.path) not in allowed]
        warnings += [(rule.id, f"{h.path}:{h.number}: excepted by {EXCEPTIONS}: {h.text}") for h in hits if h not in own]
        if own:
            kept.append((rule, own))
    return kept, warnings


def settle(found: list[tuple[Rule, list[Added]]], warnings: list[tuple[str, str]]):
    """measure()'s hits as check()'s (refusals, warnings): an amount (NetHit.additive) at or under its limit is no
    finding, a fact (a new file, a file whose braces app-type could not follow) always is, and a warning hit
    (NetHit.warn) is a warning."""
    refusals, warnings = [], list(warnings)
    for rule, hits in found:
        hits = [h for h in hits if not (isinstance(h, NetHit) and h.additive and h.excess <= 0)]
        warnings += [(rule.id, f"{h.path}:{h.number}: {h.text}") for h in hits if getattr(h, "warn", False)]
        hits = [h for h in hits if not getattr(h, "warn", False)]
        if hits:
            refusals.append((rule, hits))
    return refusals, warnings


def measure(repo: Path, base: str, head: str) -> tuple[list[tuple[Rule, list[Added]]], list[tuple[str, str]]]:
    """([(rule, every hit, measurements and warning hits included)], warnings) for what HEAD adds over BASE."""
    # Fixed prefixes: a user's diff.noprefix / diff.srcPrefix would otherwise drop every file from the parse. No
    # inter-hunk context: a user's diff.interHunkContext would join nearby hunks with unchanged lines between them.
    specs = ["--", SWIFT_SOURCES, SWIFT_TESTS, *SWIFT_IOS, *SHIPPED_BUILD_SPECS, *SHELL_SPECS]
    env = {k: v for k, v in os.environ.items() if k not in ("GIT_INDEX_FILE", "GIT_WORK_TREE")}
    # The content diff and the blob read each decompress the same objects: on the slowest real pushes (242 files,
    # load 37) each took 0.7-1 s one after the other. The changed paths come first from a cheap name-only diff, so
    # the blobs are read while the content diff runs.
    diff_proc = subprocess.Popen(["git", "-C", str(repo), "diff", "-U0", "--inter-hunk-context=0", "--no-color",
                                  "--no-renames", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/", base, head,
                                  *specs],
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
    names = git(repo, "diff", "--name-only", "--no-renames", base, head, check=False)
    early = sorted(p for p in set(names.split("\n")) if p and in_diff_scope(p))
    blob_ids: dict[tuple[str, str], str] = {}
    texts = blobs(repo, [(head, p) for p in early] + [(base, p) for p in early] + [(head, BENCHES)] + owner_specs(base, head)
                  + [(head, MANIFEST), (base, MANIFEST), (head, THREADING_DOC), (head, PACKAGE_MANIFEST)], blob_ids)
    diff = diff_proc.communicate()[0].decode("utf-8", "replace")
    changes = parse_diff(diff)
    warnings: list[tuple[str, str]] = []
    if diff.strip() and not changes:
        warnings.append(("guardrails", "could not read this push's diff, so no rule ran on it (fail open); tell the "
                         "Performance Lead (PL-guardrails) with the output of: git diff -U0 " + f"{base} {head} | head"))
    elif diff_proc.returncode:
        # A diff that dies partway (a partial clone's blob fetch failing) parses to the files it printed: the rules
        # would run on a part of the push and a whole-tree count (--sites) would read as debt paid down.
        warnings.append(("guardrails", f"could not read all of this push's diff (git diff exited {diff_proc.returncode}),"
                         " so the rules ran on part of it (fail open); retry the push, or tell the Performance Lead "
                         "(PL-guardrails) with the output of: git diff -U0 " + f"{base} {head} | tail"))
    paths = sorted(changes)
    late = [p for p in paths if p not in set(early)]  # none unless git lists a path one way only
    if late:
        texts.update(blobs(repo, [(head, p) for p in late] + [(base, p) for p in late], blob_ids))
    LEX_CACHE["dir"] = lex_cache_dir(repo)
    load_blocking_context(texts, head)
    for path in paths:
        change = changes[path]
        # A side with changed lines has the file: git lists no added line of a path absent at head.
        for rev, lines in ((head, change.added), (base, change.removed)):
            if lines and (rev, path) not in texts:
                raise git_batch.GitError(f"{path} has changed lines but no text at {rev}")
        text = texts.get((head, path), "")
        change.head_lines = text.split("\n")
        change.base_lines = texts.get((base, path), "").split("\n")
        change.has_perf_hot = "perf-hot:" in text
        change.memo["blobs"] = (blob_ids.get((head, path)), blob_ids.get((base, path)))
    head_types = GenericTypes(repo, head, [texts.get((head, p), "") for p in paths])
    base_types = GenericTypes(repo, base, [texts.get((base, p), "") for p in paths])
    head_targets = swift_scope.package_targets(texts.get((head, MANIFEST), ""))
    base_targets = swift_scope.package_targets(texts.get((base, MANIFEST), ""))
    try:
        # Classes in extensions of a type whose generic signature the push changes, in files it does not change.
        context_files, causes = generic_signature_context(repo, head, changes, head_types, base_types)
    except Exception as error:  # fail open for this reading only: the rules still judge the push's own files
        context_files, causes = [], {}
        warnings.append(("guardrails", check_failure("generic-signature context", error)))
    head_observed = ObservedTypes(repo, head, [texts.get((head, p), "") for p in paths])
    base_observed = ObservedTypes(repo, base, [texts.get((base, p), "") for p in paths])
    for change in [changes[p] for p in paths] + context_files:
        change.head_types, change.base_types = head_types, base_types
        change.head_observed, change.base_observed = head_observed, base_observed
        change.head_main = main_by_default(change.path, head_targets)
        change.base_main = main_by_default(change.path, base_targets)
    files = [changes[p] for p in paths]
    moved = collections.Counter(r.text.strip() for c in files for r in c.removed if r.text.strip())
    found = []
    for rule in RULES:
        # The unchanged context files hold no added or removed line: only their touched context can add debt.
        scoped = [f for f in files + context_files if f.path.startswith(rule.scope) or f.path.endswith(rule.scope)]
        try:
            hits = rule.find(scoped, moved)
        except Exception as error:  # fail open for this rule only: a bug in one rule must not switch off the rest
            warnings.append(("guardrails", check_failure(f"rule {rule.id}", error)))
            continue
        hits = [Attributed(h.path, h.number, h.text, causes[h.path]) if h.path in causes and type(h) is Added else h
                for h in hits]
        if hits:
            found.append((rule, hits))
    try:
        benches = json.loads(texts[(head, BENCHES)]) if (head, BENCHES) in texts else {}
    except json.JSONDecodeError:
        benches = {}
    try:
        warnings += [("perf-hot", w) for w in perf_hot_warnings(changes, benches)]
    except Exception as error:  # a broken warning must not switch off the refusals above
        warnings.append(("guardrails", check_failure("perf-hot", error)))
    owners = owners_text(texts, base, head)
    if owners is not None:
        names_list = [f for f in names.split("\n") if f]
        try:
            warnings += [("owner", w) for w in owner_warnings(names_list, parse_owners(owners))]
        except Exception as error:  # a broken warning must not switch off the refusals above
            warnings.append(("guardrails", check_failure("owner", error)))
    return found, warnings


def load_push_range():
    """push_range.py next to this file: which commits a push owns (the gate and the arch ratchet use it too)."""
    name = "cmux_next_push_range"
    if name in sys.modules:
        return sys.modules[name]
    spec = importlib.util.spec_from_file_location(name, HERE / "push_range.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module  # dataclasses resolve their module through sys.modules
    spec.loader.exec_module(module)
    return module


def check_own(repo: Path, base: str, head: str, before=()):
    """check() for the push's own range (push_range.OwnRange: BASE, HEAD and the BEFORE ranges it does not own).

    No BEFORE: check(base, head). A merge (BEFORE holds the old remote head's range over the upstream it started
    from): what HEAD adds over BASE (the merged upstream) less what each BEFORE range adds (push_range.less), so
    neither upstream's lines nor what the branch pushed before count, and an upstream removal never pays for a
    line the branch adds. Line hits are matched by rule, file and text. A count rule's bucket counts its amount
    less the BEFORE ranges' amounts of that bucket (push_range.own_count) against the bucket's limit; a bucket
    that is a fact (a new file) is the push's only when no BEFORE range has it. The warnings are BASE..HEAD's,
    with every warning hit's amount taken the same way, plus any rule that failed on a BEFORE range.
    """
    if not before:
        return excepted(repo, head, *settle(*measure(repo, base, head)))
    push_range = load_push_range()
    # The ranges share most of their objects and each measure() waits on git most of the time: run them together
    # (the slowest real merge push paid 2 x 1.3 s one after the other).
    with concurrent.futures.ThreadPoolExecutor(max_workers=1 + len(before)) as pool:
        results = list(pool.map(lambda pair: measure(repo, *pair), [(base, head), *before]))
    found, warnings = results[0]
    others = []
    for theirs, other_warnings in results[1:]:
        # A rule that failed on one range is off for this push even when it ran on the others.
        warnings += [w for w in other_warnings if w[0] == "guardrails" and w not in warnings]
        others.append({rule.id: hits for rule, hits in theirs})
    mine = {rule.id: hits for rule, hits in found}
    own = []
    for rule in RULES:
        hits = mine.get(rule.id, [])
        prior = [other.get(rule.id, []) for other in others]
        if not rule.net:
            kept = push_range.less(hits, prior, key=lambda h: (h.path, h.text.strip()))
        else:
            # Every bucket either side measured: one only the other side has is an amount the push took back.
            by_bucket = {h.bucket: h for h in hits}
            buckets = dict.fromkeys([h.bucket for h in hits] + [h.bucket for side in prior for h in side
                                                                 if isinstance(h, NetHit)])
            kept = [h for b in buckets if (h := own_net_hit(push_range, by_bucket.get(b), prior, b)) is not None]
        if kept:
            own.append((rule, kept))
    return excepted(repo, head, *settle(own, warnings))


def own_net_hit(push_range, hit: NetHit | None, prior: list[list[Added]], bucket: str) -> NetHit | None:
    """The push's own part of BUCKET: HIT (None: only the PRIOR ranges measured it) less the PRIOR ranges' amounts
    of BUCKET, or None when the push owns none of it."""
    theirs = [h for side in prior for h in side if isinstance(h, NetHit) and h.bucket == bucket]
    if not theirs:
        return hit
    model = hit or theirs[0]
    if not model.additive:
        return None  # a fact (a new file) the other side already had: not this push's
    now = hit.excess + hit.limit if hit is not None else 0
    had = [h.excess + h.limit for h in theirs]
    mine = push_range.own_count(now, had)
    if hit is not None and mine == now:
        return hit
    text = (f"{hit.text}; " if hit is not None else f"[{bucket}] ") + (
        f"this push's own: {mine:+d} ({now:+d} over the merged upstream, less {sum(had):+d} the other side already "
        "had: the branch's last push)")
    return dataclasses.replace(model, text=text, excess=mine - model.limit)


def check_push(repo: Path, base: str, head: str, upstream_ref: str = UPSTREAM):
    """check() for a push of HEAD whose remote head is BASE: check_own() over push_range.own_range().

    A branch merged with or rebased onto feat-cmux-next pushes every line others landed there since its fork
    point. CI never runs these rules, so those lines can carry debt the push did not write (a skip reason, a
    clone with old or no hooks, --no-verify): they never count (push_range.py has the exact rule).
    """
    own = load_push_range().own_range(repo, head, [base], upstream_ref)
    return check_own(repo, own.base, own.head, own.before)


def parse_skip(value: str) -> tuple[set[str], str | None]:
    """(rule ids, error) from a CMUX_GUARDRAILS_SKIP_REASON of the form "<rule>[,<rule>]: <why>"."""
    known = sorted(rule.id for rule in RULES)
    named, colon, why = value.partition(":")
    ids = {r.strip() for r in named.split(",") if r.strip()}
    if not colon or not why.strip() or not ids:
        return set(), f'{SKIP_ENV} must be "<rule>[,<rule>]: <why>" (rules: {", ".join(known)})'
    unknown = sorted(ids - set(known))
    if unknown:
        return set(), f"{SKIP_ENV} names no rule {', '.join(unknown)} (rules: {', '.join(known)})"
    return ids, None


def format_report(refusals, warnings) -> tuple[str, bool]:
    """The text to print and whether the push is refused.

    CMUX_GUARDRAILS_SKIP_REASON="<rule>[,<rule>]: <why>" lets only the named rules through; the others still
    refuse, and a value that names no known rule skips nothing.
    """
    lines = []
    if warnings:
        lines.append("guardrails: warnings (never refuse):")
        lines += [f"  [{kind}] {text}" for kind, text in warnings]
    skip = os.environ.get(SKIP_ENV, "").strip()
    skip_ids, skip_error = parse_skip(skip) if skip else (set(), None)
    skipped = [(rule, hits) for rule, hits in refusals if rule.id in skip_ids]
    refusals = [(rule, hits) for rule, hits in refusals if rule.id not in skip_ids]
    for rule, hits in skipped:
        first = hits[0]
        lines.append(f"guardrails: SKIPPED by {SKIP_ENV}={skip!r}: [{rule.id}] {len(hits)} hit(s), first "
                     f"{first.path}:{first.number}. Say so in your report.")
    if not refusals:
        return "\n".join(lines), False
    lines.append("guardrails: this push adds architecture debt (scripts/cmux-next/guardrails.py):")
    for rule, hits in refusals:
        lines.append(f"  [{rule.id}] {rule.title}")
        for hit in hits[:20]:
            lines.append(f"    {hit.path}:{hit.number}: {hit.text.strip()[:140]}")
            if getattr(hit, "cause", ""):
                lines.append(f"      ({hit.cause})")
        if len(hits) > 20:
            lines.append(f"    ... {len(hits) - 20} more")
        lines.append(f"    why: {rule.why}")
        lines.append(f"    do:  {rule.fix}")
        if rule.escape:
            lines.append(f"    reviewed escape: `{rule.escape}` (only when it is true)")
    if skip_error:
        lines.append(f"guardrails: {skip_error}; it skipped nothing.")
    elif skip_ids:
        lines.append(f"guardrails: {SKIP_ENV} skips only {', '.join(sorted(skip_ids))}; the rules above still refuse.")
    lines.append(f"Skip once (only with a real reason): {SKIP_ENV}=\"<rule>[,<rule>]: <why>\" git push ...; "
                 "it skips only the named rules; say it in your report. Debt counts: plans/cmux-next/codebase-health.md.")
    return "\n".join(lines), True


ARCH_RATCHET = "arch-ratchet.py"


class Ratchet:
    """The arch ratchet (arch-ratchet.py next to this file) for RANGES, running on a thread from the start.

    Its cost is the Swift files it reads (git) and analyzes (Python, about 1 ms per file; arch_counts'
    FactsCache keeps every analyzed content, so a warm push analyzes only new contents); the ratchet report
    prints how many. A caller that starts it before other work pays what is left of it at finish(), but the
    analysis shares the interpreter with that work, so it is not free beside CPU-bound scanners. It fails
    open on a missing or broken script or an error: a warning, and the push goes through. A slow run is not
    an error: finish() waits for its answer. The 20 s wait that passed the push (2026-10-28, for the git
    deadlock arch_counts._ObjectReader fixed) let 7c99189e2ce's app_lines +2 through on a busy Mac (TIP RED
    1014, 2026-10-31); a hang is bounded by prepush-gate's watchdog (CMUX_NEXT_GATE_LIMIT_SECONDS), which
    refuses the push and prints every thread's stack.
    """

    def __init__(self, repo: Path, ranges: list, scripts_dir: Path | None = None) -> None:
        self.out: list[str] = []
        self.refused = False
        self.error: str | None = None
        self.thread: threading.Thread | None = None
        self.waited = 0.0  # seconds finish() waited for the thread (prepush-gate --timings prints it)
        script = (scripts_dir or HERE) / ARCH_RATCHET
        try:
            if not script.is_file():
                self.error = f"{script} is missing; rerun scripts/install-git-hooks.sh"
                return
            spec = importlib.util.spec_from_file_location("cmux_next_arch_ratchet", script)
            module = importlib.util.module_from_spec(spec)
            sys.modules[spec.name] = module  # dataclasses resolve their module through sys.modules
            spec.loader.exec_module(module)
        except (Exception, SystemExit) as error:
            self.error = f"{ARCH_RATCHET} failed ({type(error).__name__}: {error})"
            return

        def run() -> None:
            try:
                self.refused = bool(module.run_push(repo, ranges, out=self.out))
            except (Exception, SystemExit) as error:  # run_push fails open itself; this is the last guard
                self.error = f"{ARCH_RATCHET} failed ({type(error).__name__}: {error})"

        self.thread = threading.Thread(target=run, name="arch-ratchet", daemon=True)
        self.thread.start()

    def finish(self) -> tuple[str, bool]:
        """(the ratchet's report, whether it refuses the push)."""
        if self.thread is not None:
            started = time.monotonic()
            self.thread.join()
            self.waited = time.monotonic() - started
        lines = list(self.out)
        if self.error:
            lines.append(f"guardrails: WARNING: {self.error}; the arch ratchet was not applied to this push. Tell the "
                         "Performance Lead with this line.")
        return "\n".join(lines), self.refused and self.error is None


def start_ratchet(repo: Path, ranges: list) -> Ratchet:
    """Start the arch ratchet for RANGES now (prepush-gate calls this before its scanners)."""
    return Ratchet(repo, ranges)


GHOSTTY_NEXT = "ghostty-next"
GHOSTTY_KIT = "Packages/Shared/CmuxGhosttyKit/Package.swift"
GHOSTTY_PIN = re.compile(r"ghostty-next/releases/download/xcframework-([0-9a-f]{40})-")


def ghostty_pin_problem(repo: Path, base: str, head: str, before=()) -> str | None:
    """The refusal when the push's own range (BASE..HEAD less the BEFORE ranges it does not own,
    push_range.OwnRange) changes the ghostty-next gitlink or the GhosttyNextKit pin and HEAD's two name different
    ghostty-next commits (769ae064b16 moved the gitlink and left the app on a binary two pins behind its source).
    A mismatch others landed refuses nobody: a range that does not change either file passes."""
    def changes(a: str, b: str) -> bool:
        return bool(git(repo, "diff", "--name-only", "--no-renames", a, b, "--", GHOSTTY_NEXT, GHOSTTY_KIT,
                        check=False).strip())
    if not changes(base, head) or any(changes(a, b) for a, b in before):
        return None
    link = git(repo, "ls-tree", head, GHOSTTY_NEXT, check=False).split()
    gitlink = link[2] if len(link) >= 3 and link[1] == "commit" else None
    manifest = git(repo, "show", f"{head}:{GHOSTTY_KIT}", check=False)
    pinned = GHOSTTY_PIN.search(manifest)
    if gitlink is None or pinned is None or pinned.group(1) == gitlink:
        return None  # no submodule or no pin in this tree: nothing to compare
    return ("guardrails: this push leaves the ghostty-next source and its binary on different commits:\n"
            f"  [ghostty-pin] the {GHOSTTY_NEXT} gitlink is {gitlink[:12]}, but {GHOSTTY_KIT}'s GhosttyNextKit "
            f"url downloads the xcframework built at {pinned.group(1)[:12]}\n"
            "    why: the app links the pinned binary, so it runs code other than its source, and the next landing "
            "that takes either side moves the other back without a word\n"
            f"    do:  publish the xcframework for {gitlink[:12]} (a ghostty-next release "
            f"xcframework-{gitlink}-apple-vN) and change the url and checksum in the same push, or set the gitlink "
            f"back to {pinned.group(1)[:12]}")


def run_push(repo: Path, ranges: list, ratchet: Ratchet | None = None) -> bool:
    """Print the guardrails report for the pushed RANGES: the line rules (check_own per range) and the arch
    ratchet (started here unless the caller started it). True when either refuses the push.

    RANGES are push_range.OwnRange values (prepush-gate passes the ones its scanners judged, so all three judge
    the same commits); a (base, head) pair is a push whose remote head is base (push_range.as_own_ranges)."""
    ranges = load_push_range().as_own_ranges(repo, ranges)
    ratchet = ratchet or Ratchet(repo, ranges)
    refused = False
    for own in ranges:
        # Fail open per range: a range the checker could not judge goes through; one it judged keeps its answer.
        try:
            refusals, warnings = check_own(repo, own.base, own.head, own.before)
            text, refuse = format_report(refusals, warnings)
        except (Exception, SystemExit) as error:  # SystemExit: git() exits on a failed git call
            print(f"prepush-gate: WARNING: guardrails.py failed ({type(error).__name__}: {error}) on "
                  f"{own.base[:11]}..{own.head[:11]}; not applied to that range. Tell the Performance Lead "
                  "(PL-guardrails) with this line.", file=sys.stderr)
            continue
        if text:
            print(text)
        refused = refused or refuse
        try:
            pin = ghostty_pin_problem(repo, own.base, own.head, own.before)
        except Exception as error:  # fail open: a broken check must not stop the push
            pin = None
            print(f"guardrails: {check_failure('ghostty-pin', error)}")
        if pin:
            print(pin)
            refused = True
    try:
        for line in owner_route(repo, ranges):
            print(line)
    except Exception as error:  # fail open: a broken route must not stop the push
        print(f"guardrails: {check_failure('owner-route', error)}")
    text, refuse = ratchet.finish()
    if text:
        print(text)
    return refused or refuse


def tree_sites(repo: Path, head: str, rule_id: str) -> list[str]:
    """Every site RULE_ID finds in HEAD's whole tree (base debt included), as `path:line: text`, sorted.

    The rule judges what HEAD adds over the empty tree, so each count is the debt a slice of work pays down
    (threading item 1, #25852: `--sites main-blocking` counts the main-thread blocking sites). A warning rule's
    sites (maybe-main-blocking) count the same way."""
    # The empty tree (git knows it without storing it), not a written empty commit: no loose objects.
    empty = subprocess.run(["git", "-C", str(repo), "hash-object", "-t", "tree", "--stdin"], input=b"",
                           capture_output=True, check=True).stdout.decode().strip()
    found, warnings = measure(repo, empty, git(repo, "rev-parse", head).strip())
    # measure() fails open (a warning) when the diff, the generic-signature context or this rule fails; a count
    # that silently left the rule out would read as debt paid down, so the count fails closed instead.
    failed = [text for source, text in warnings if source == "guardrails"
              and text.startswith(("could not read", "generic-signature context", f"rule {rule_id} "))]
    if failed:
        raise SystemExit("guardrails --sites: no count, the rule did not run on the whole tree:\n" + "\n".join(failed))
    refusals, _ = settle(found, [])
    sites = [(h.path, h.number, h.text.strip()) for rule, hits in refusals if rule.id == rule_id for h in hits]
    sites += [(h.path, h.number, h.text.strip()) for rule, hits in found if rule.id == rule_id
              for h in hits if getattr(h, "warn", False) and not (isinstance(h, NetHit) and h.additive and h.excess <= 0)]
    # Numeric line order (File.swift:34 before File.swift:161), sorted before formatting so a ':' in a path is fine.
    return [f"{path}:{number}: {text}" for path, number, text in sorted(sites)]

def tree_hits(repo: Path, rev: str, rule_ids: list[str]) -> dict[str, list[Added]]:
    """{rule id: every hit of that line rule in the whole tree at REV} (`--tree-hits`): each file in the rule's scope
    is judged as if a push added all of it, so the hits are the debt a push that rewrote it would add. Only for rules
    judged per line (not app-size or app-type)."""
    sha = git(repo, "rev-parse", rev).strip()
    rules = {rule.id: rule for rule in RULES}
    unknown = [r for r in rule_ids if r not in rules or rules[r].net]
    if unknown:
        raise SystemExit(f"guardrails: --tree-hits takes line rules only; not one: {', '.join(unknown)}")
    scopes = sorted({prefix for r in rule_ids for prefix in rules[r].scope})
    paths = [p for p in git(repo, "ls-tree", "-r", "--name-only", sha, "--", *scopes).splitlines() if p.endswith(".swift")]
    texts = blobs(repo, [(sha, p) for p in paths] + [(sha, MANIFEST), (sha, THREADING_DOC)])
    load_blocking_context(texts, sha)
    targets = swift_scope.package_targets(texts.get((sha, MANIFEST), ""))
    sources = [texts.get((sha, p), "") for p in paths]
    types, observed = GenericTypes(repo, sha, sources), ObservedTypes(repo, sha, sources, complete=True)
    # Build one FileChange per file and share its cached head Version / observation_text across all rules.
    all_fast = all(getattr(rules[r].find, "_fast_tree_ok", False) for r in rule_ids)
    dir_main: dict[str, bool] = {}
    all_changes: list[FileChange] = []
    for path in paths:
        raw = texts.get((sha, path))
        if raw is None:
            continue
        lines = raw.split("\n")
        added = [] if all_fast else [Added(path, i + 1, line) for i, line in enumerate(lines)]
        change = FileChange(path, lines, added=added, is_new=True, head_types=types, base_types=types,
                            head_observed=observed, base_observed=observed)
        parent = path.rsplit("/", 1)[0] if "/" in path else ""
        is_main = dir_main.get(parent)
        if is_main is None:
            is_main = dir_main[parent] = main_by_default(path, targets)
        change.head_main = change.base_main = is_main
        change.memo["_full_tree_file"] = True
        change.memo["_raw_text"] = raw
        all_changes.append(change)
    out = {}
    for rule_id in rule_ids:
        rule = rules[rule_id]
        changes = [c for c in all_changes if c.path.startswith(rule.scope)]
        out[rule_id] = rule.find(changes, collections.Counter())
    return out


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo")
    parser.add_argument("--base")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--list", action="store_true", help="print the rules")
    parser.add_argument("--main-thread-counts", metavar="REV", nargs="?", const="HEAD",
                        help="print main-hop and blocking counts at REV (default HEAD) as JSON and exit")
    parser.add_argument("--sites", metavar="RULE",
                        help="print every site of RULE in HEAD's whole tree and their count (base debt included)")
    parser.add_argument("--tree-hits", metavar="RULE[,RULE]",
                        help="print every hit of the named line rules in the whole tree at --head (default HEAD) and "
                             "exit: the debt base already has, which never refuses a push")
    args = parser.parse_args(argv)
    if args.sites and (args.main_thread_counts or args.base or args.list or args.tree_hits):
        parser.error("--sites judges HEAD's whole tree: it takes no --base, --list, --tree-hits or --main-thread-counts")
    if args.tree_hits:
        repo = Path(args.repo or git(Path.cwd(), "rev-parse", "--show-toplevel").strip())
        found = tree_hits(repo, args.head, [r.strip() for r in args.tree_hits.split(",") if r.strip()])
        for rule_id, hits in found.items():
            for hit in hits:
                print(f"{rule_id}\t{hit.path}:{hit.number}: {hit.text.strip()[:160]}")
        for rule_id, hits in found.items():
            print(f"guardrails: {rule_id}: {len(hits)} hit(s) in {len({h.path for h in hits})} file(s) at {args.head}")
        return 0
    if args.main_thread_counts:
        repo = Path(args.repo or git(Path.cwd(), "rev-parse", "--show-toplevel").strip())
        print(json.dumps(main_thread_counts(repo, args.main_thread_counts), indent=2))
        return 0
    if args.sites:
        if args.sites not in {rule.id for rule in RULES}:
            raise SystemExit(f"guardrails: no rule {args.sites} (--list prints them)")
        repo = Path(args.repo or git(Path.cwd(), "rev-parse", "--show-toplevel").strip())
        sites = tree_sites(repo, args.head, args.sites)
        for site in sites:
            print(site)
        print(f"guardrails --sites {args.sites}: {len(sites)} at {git(repo, 'rev-parse', '--short=11', args.head).strip()}")
        return 0
    if args.list:
        for rule in RULES:
            print(f"{rule.id}: {rule.title}\n  why: {rule.why}\n  do:  {rule.fix}\n  escape: {rule.escape or '-'}")
        print("arch ratchet rows (arch-ratchet.py --list-rules; escape: a dated exception file "
              "plans/cmux-next/arch-exceptions/<id>.json)")
        return 0
    repo = Path(args.repo or git(Path.cwd(), "rev-parse", "--show-toplevel").strip())
    started = time.monotonic()
    push_range = load_push_range()
    try:
        # A run by hand fetches the shared base first, as a push does (push_range.manual_range); a failed fetch is
        # in the note describe() prints, so a stale base is named, not used silently.
        manual = getattr(push_range, "manual_range", None) or push_range.own_range
        own = push_range.given_range(repo, args.base, args.head) if args.base else manual(repo, args.head)
    except ValueError as error:
        raise SystemExit(f"guardrails: {error}")
    print(f"guardrails: judging {own.describe()}")
    refused = run_push(repo, [own])
    print(f"guardrails: {'refused' if refused else 'ok'} ({time.monotonic() - started:.2f}s)")
    return 1 if refused else 0


if __name__ == "__main__":
    sys.exit(main())
