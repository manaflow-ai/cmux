#!/usr/bin/env python3
# Reads (scripts/ci/guard_step_inputs.py; check_pool_affected.py --verify --match check-main-actor-work.py holds it):
# guard-inputs: Packages/macOS/CmuxNext/Package.swift Packages/macOS/CmuxNext/Sources/**/*.swift
"""Ratchet for heavy non-UI work on the main actor in CmuxNext.

plans/cmux-next/architecture.md section 5a: the main thread never waits and
does no unbounded work. check-concurrency.sh bans blocking calls; this check
flags CPU work whose cost grows with its input when it sits in main-actor code:
whole-input line splits, string scans inside loops, regular expressions, JSON
and property-list decoding, directory walks and process launches.

Main-actor code is every declaration of a `uiSwiftSettings` target in
Packages/macOS/CmuxNext/Package.swift (`.defaultIsolation(MainActor.self)`)
that is not inside a `nonisolated` or `@concurrent` declaration, an `actor`,
or a `Task.detached` closure, plus every `@MainActor` declaration in the other
targets. The scope tracking is lexical (brace depth), so it is a heuristic.

A reviewed exception is a row in scripts/cmux-next/main-actor-exemptions.toml (RFD 0226, "Exemptions live in one
owned file"): `file`, `site` (a piece of the exempted code line), `reason`, `bound`, and `ui_type` when the line
works on an AppKit (NS...) or Core Animation (CA...) object. The file is the friend list, owned in
.github/CODEOWNERS, like Chrome's base/threading/thread_restrictions.h. There is no inline exception: a
`main-actor-ok` comment in Sources is a hit of INLINE_RULE, which no baseline holds, and a row whose site matches no
line fails too, so the file is the whole list. A row without a UI type silences the hits on its line but counts as
a hit of UNTYPED_RULE itself, so the old untyped ones ratchet down to none.

The check is a ratchet: scripts/cmux-next/main-actor-work-baseline.json holds
the per-file, per-rule hit counts of origin/feat-cmux-next. A count above the
baseline fails; a count below it asks for a baseline update
(`--update-baseline`). Move the work off the main actor (a `nonisolated`
type, a `@concurrent` function, an actor, or the Rust daemon) instead of
raising the baseline.

--changed-range BASE..TIP (a pull request's gate, ci/steps.toml next-main-actor-work) reads only the Sources
files `git diff BASE TIP` names: the baseline is per file and rule, so a changed file's verdict is the whole-tree
run's. A change to Package.swift (which targets are main-actor), this script, its baseline or the exemptions file
reads every file.

Usage: scripts/cmux-next/check-main-actor-work.py [--root <repo>] [--update-baseline] [--list]
                                                  [--changed-range BASE..TIP]
"""

from __future__ import annotations

import argparse
import contextlib
import multiprocessing
import json
import os
import posixpath
import re
import subprocess
import sys
import threading
from typing import NamedTuple

try:
    from toml_compat import load as load_toml
except ModuleNotFoundError:
    # `python -I script.py` omits the script directory from sys.path.
    sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
    from toml_compat import load as load_toml

PACKAGE = "Packages/macOS/CmuxNext"
BASELINE = "scripts/cmux-next/main-actor-work-baseline.json"

RULES: list[tuple[str, re.Pattern[str]]] = [
    ("line split of a whole input",
     re.compile(r"\.components\(separatedBy:\s*(\"\\n\"|\.newlines)|\.split\((separator:\s*\"\\n\"|whereSeparator:\s*\\\.isNewline)"
                r"|\.enumerateLines\b|\.split\(omittingEmptySubsequences:[^)]*\\\.isNewline")),
    ("regular expression",
     re.compile(r"\bNSRegularExpression\(|\btry\s+Regex\(|\bRegex\s*\{|(?<![\w/])#/|\.matches\(in:|\.firstMatch\(of:|\.wholeMatch\(of:")),
    ("JSON / property-list decode",
     re.compile(r"\bJSONDecoder\(\)|\bJSONSerialization\.jsonObject\(|\bPropertyListDecoder\(\)|\bPropertyListSerialization\.propertyList\(")),
    # The encode half (2026-11-21, Leo's NIGHTLY: a page call's 512 KB `newTab.warm` parsed and written again with
    # sorted keys on the main actor). Encode off the main actor, or keep the text the sender made.
    ("JSON / property-list encode",
     re.compile(r"\bJSONSerialization\.data\(withJSONObject:|\bJSONEncoder\(\)|\bPropertyListEncoder\(\)"
                r"|\bPropertyListSerialization\.data\(fromPropertyList:")),
    # Sorting every object's keys costs a comparison sort per object: only where something reads the order or
    # compares the text (a digest, a dedupe), with a row in EXEMPTIONS whose reason says why the order is read.
    ("JSON encode with sorted keys",
     re.compile(r"\.sortedKeys\b")),
    ("directory walk",
     re.compile(r"\.enumerator\((at|atPath):|\.contentsOfDirectory\((at|atPath):|\.subpathsOfDirectory\(|\.subpaths\(atPath:")),
    ("process launch",
     re.compile(r"\bProcess\(\)|\bposix_spawn\(")),
    # Calls that wait on another process, the kernel or the disk: their time is not this code's to bound.
    # check-concurrency.sh refuses the waits, sleeps, locks, sync hops and file reads outright; these have no
    # checked seam yet, so they are ratcheted here (plans/cmux-next/main-thread-guarantee-DESIGN.md, layer 1).
    ("keychain call (securityd IPC; can wait on a prompt)",
     re.compile(r"\bSecItem(CopyMatching|Add|Update|Delete)\(|\bSecKeychain\w*\(")),
    ("trust evaluation (can fetch revocation over the network)",
     re.compile(r"\bSecTrustEvaluate(WithError)?\(")),
    ("Accessibility IPC (waits up to 6 s on an app that does not answer)",
     re.compile(r"\bAXUIElement(CopyAttributeValues?|CopyMultipleAttributeValues|CopyAttributeNames|SetAttributeValue"
                r"|PerformAction|CopyElementAtPosition|CopyParameterizedAttributeValue|CopyActionNames|IsAttributeSettable)\(")),
    ("window-server list query (CGWindowList*)",
     re.compile(r"\bCGWindowList(CopyWindowInfo|CreateImage|CreateImageFromArray|CreateDescriptionFromArray)\(")),
    ("DNS lookup",
     re.compile(r"\bgetaddrinfo\(|\bgethostbyname2?\(|\bgetnameinfo\(|\bCFHostStartInfoResolution\(")),
    ("child wait (waitpid blocks until the child exits)",
     re.compile(r"(?:^|[^.\w]|Darwin\.)(waitpid|wait4|waitid)\(")),
    ("fsync (waits for the disk)",
     re.compile(r"(?:^|[^.\w]|Darwin\.)fsync\(|\bF_FULLFSYNC\b|\bF_BARRIERFSYNC\b")),
    ("SQLite statement",
     re.compile(r"\bsqlite3_(exec|step|prepare(_v[23])?|open(_v2)?|close(_v2)?|wal_checkpoint(_v2)?)\(")),
    ("synchronous file write or file-system change",
     # A FileManager receiver only (`FileManager.default`, `.checked`, or a local named manager/fileManager/fm):
     # `menu.removeItem(at:)` is an NSMenu, not a file.
     re.compile(r"\.write\(to(File)?:|\.blockingWrite\(to:|(\bFileManager(\.(default|checked))?|\b(manager|fileManager|fm))"
                r"\.(createDirectory|removeItem|moveItem|copyItem|linkItem|replaceItemAt|trashItem|createFile"
                r"|createSymbolicLink|setAttributes)\(")),
]
# A string scan inside a loop is quadratic when the loop advances by a small
# step: flag scan calls within LOOP_WINDOW lines after a `while`/`repeat`.
LOOP = re.compile(r"^\s*(\}\s*)?(while\b|repeat\s*\{)")
LOOP_WINDOW = 12
SCAN = re.compile(r"\.range\(of:|\.firstRange\(of:|\.firstIndex\(of:|\.lastIndex\(of:|\.index\(after:|\.index\([^)]*offsetBy:"
                  r"|\.components\(separatedBy:|\.distance\(from:|\.hasPrefix\(|\.contains\(\"")
LOOP_RULE = "string scan inside a loop"

# A main-actor Task per incoming line/event: an unbounded backlog of main-actor
# work under a burst (the 2026-10-09 nightly hang). Batch with
# MainActorLineBatch (CmuxNextAgentActivity) instead.
PER_LINE_CALLBACK = re.compile(r"\b(onLine|onEvent|onMessage|onFrame|onChunk):\s*\{|\bsetEventHandler\s*\{|\breadabilityHandler\s*=|for\s+(try\s+)?await\s+\w+\s+in\b")
MAIN_TASK = re.compile(r"\bTask\s*(\(priority:[^)]*\))?\s*\{\s*(\[[^\]]*\]\s*)?@MainActor\b")
PER_LINE_WINDOW = 1
PER_LINE_RULE = "a main-actor Task per line or event (batch with MainActorLineBatch)"

# Lawrence, 2026-11-27 (#cmux-agent, after the cmux#59531 sidebar hang): "Make `main-actor-ok` a hard failure for
# anything that isn't AppKit or Core Animation. The comment should have to name the UI type it touches, not how
# small the data is ... enforce this now". So a row names the AppKit (NS...) or Core Animation (CA...) type its line
# touches in `ui_type`. A row with none, or with a Foundation data type, still silences the hits on its line, but
# counts as a hit of UNTYPED_RULE itself, ratcheted per file like every other rule: no new one passes, the old ones
# only go down.
UI_TYPE = re.compile(r"(?:NS|CA)[A-Z]\w*")
# NS-prefixed Foundation types are data, not UI: naming one is the "the data is small" reason in other words.
FOUNDATION_NS = frozenset((
    "NSArray", "NSAttributedString", "NSCache", "NSCondition", "NSData", "NSDate", "NSDecimalNumber", "NSDictionary",
    "NSError", "NSFileCoordinator", "NSFileManager", "NSIndexSet", "NSLock", "NSMutableArray",
    "NSMutableAttributedString", "NSMutableData", "NSMutableDictionary", "NSMutableSet", "NSMutableString",
    "NSNotification", "NSNotificationCenter", "NSNumber", "NSObject", "NSPredicate", "NSRange", "NSRecursiveLock",
    "NSRegularExpression", "NSSet", "NSSortDescriptor", "NSString", "NSTimer", "NSURL", "NSURLComponents",
    "NSURLSession", "NSUUID", "NSUserDefaults", "NSValue",
))
# RFD 0226 (cmuxterm-hq docs/rfd/0226-chrome-threading-model.md, "Exemptions live in one owned file"): Chrome lets
# the UI thread block only from a friend list in one file with its own OWNERS (base/threading/thread_restrictions.h).
# Here that file is EXEMPTIONS: one row per exempted line, with its reason and its bound, owned in .github/CODEOWNERS.
# A row names its line by `file` and `site`, a piece of the code line (whitespace collapsed), not a line number, so
# moving the code does not touch it.
EXEMPTIONS = "scripts/cmux-next/main-actor-exemptions.toml"
ROW_KEYS = ("file", "site", "reason", "bound")
UNTYPED_RULE = f"exemption row without an AppKit or Core Animation ui_type ({EXEMPTIONS})"
INLINE = re.compile(r"//\s*main-actor-ok\b")
INLINE_RULE = f"inline main-actor-ok comment (an exemption is a row in {EXEMPTIONS}, not a comment)"
STALE_RULE = f"exemption row whose site matches no line or more than one ({EXEMPTIONS}: delete or sharpen the row)"


class Row(NamedTuple):
    """One exemption: the line of FILE that holds SITE, why it stays on main, and its bound."""
    file: str
    site: str
    reason: str
    bound: str
    ui_type: str | None
    lines: int = 1

    @property
    def typed(self) -> bool:
        return self.ui_type is not None and UI_TYPE.fullmatch(self.ui_type) is not None \
            and self.ui_type not in FOUNDATION_NS


def squash(text: str) -> str:
    """TEXT with every whitespace run made one space, for matching a row's `site`."""
    return " ".join(text.split())


def load_exemptions(root: str) -> dict[str, list[Row]]:
    """{file: its rows} from EXEMPTIONS under ROOT; a malformed row stops the run (it is a reviewed file)."""
    path = os.path.join(root, EXEMPTIONS)
    if not os.path.exists(path):
        return {}
    with open(path, "rb") as handle:
        document = load_toml(handle)
    rows: dict[str, list[Row]] = {}
    for index, raw in enumerate(document.get("exemption", [])):
        missing = [key for key in ROW_KEYS if not str(raw.get(key, "")).strip()]
        extra = set(raw) - set(ROW_KEYS) - {"ui_type", "lines"}
        if missing or extra:
            raise SystemExit(f"check-main-actor-work: {EXEMPTIONS} row {index + 1}: "
                             + (f"missing {', '.join(missing)}" if missing else f"unknown key(s) {', '.join(sorted(extra))}"))
        rows.setdefault(raw["file"], []).append(
            Row(raw["file"], squash(raw["site"]), raw["reason"], raw["bound"], raw.get("ui_type"), int(raw.get("lines", 1))))
    return rows


def code_part(line: str) -> str:
    """LINE without its trailing `//` comment (a `//` inside a string literal is code), whitespace collapsed."""
    quoted = False
    index = 0
    while index < len(line):
        char = line[index]
        if char == "\\" and quoted:
            index += 2
            continue
        if char == '"':
            quoted = not quoted
        elif not quoted and line.startswith("//", index):
            return squash(line[:index])
        index += 1
    return squash(line)


COMMENT_ONLY = re.compile(r"^\s*(//|\*|/\*)")
# `BackgroundWork.run/post(_:mayBlock:)` runs its closure on a lane thread (CmuxNextWakeups/BackgroundWork.swift).
OFF_MAIN = re.compile(r"\bnonisolated\b(?!\s*\(unsafe\))|@concurrent\b|(^|\s)(distributed\s+)?actor\s+\w+|\bTask\.detached\b"
                      r"|\bDispatchQueue\.global\(|\bDispatchQueue\(label:|\bmayBlock:")
OFF_MAIN_CALL = re.compile(r"\bTask\.detached\b|\bDispatchQueue\.global\(|\bDispatchQueue\(label:"
                           r"|\bmayBlock:")
MAIN = re.compile(r"@MainActor\b")
MAIN_CLOSURE = re.compile(r"\{\s*(\[[^\]]*\]\s*)?@MainActor\b")
STRING_LITERAL = re.compile(r'"(?:\\.|[^"\\])*"')


# ---------------------------------------------------------------- Package.swift targets
# The one reader of which targets are main actor by default. check-concurrency.sh and guardrails.py read it
# through scripts/cmux-next/swift_scope.py, so every checker maps a file to the same target and isolation.

class Target(NamedTuple):
    """One target call of a Package.swift: its name, its folder and its default isolation."""
    name: str
    path: str  # the folder relative to the package root: `path:`, else Sources/<name> (Tests/<name> for a test)
    main: bool  # main actor by default: its swiftSettings name uiSwiftSettings or `.defaultIsolation(MainActor.self)`


# A target call: `.target(`, `.executableTarget(`, `.testTarget(`, `.macro(` (also `Target.target(`).
TARGET_CALL = re.compile(r"(?<![\w.])(?:Target)?\.(target|executableTarget|testTarget|macro)\s*\(")
MAIN_SETTINGS = re.compile(r"\buiSwiftSettings\b|\.defaultIsolation\(\s*MainActor\.self\s*\)")
_STRING_OPEN = re.compile(r'(#*)("""|")')
_ARGUMENT_LABEL = re.compile(r"\s*([A-Za-z_]\w*)\s*:")
_PLAIN_LITERAL = re.compile(r'"([^"\\]*)"')


_MASK_OPEN = re.compile(r'//|/\*|(#*)("""|")')
_BLOCK_COMMENT_TOKEN = re.compile(r"/\*|\*/")
_INTERP_TOKEN = re.compile(r'//|/\*|(#*)("""|")|[()]')
_NON_NL = re.compile(r"[^\n]")
_STRING_STOPS: dict[tuple[str, str], re.Pattern[str]] = {}


def _string_stop_re(hashes: str, quotes: str) -> re.Pattern[str]:
    key = (hashes, quotes)
    pat = _STRING_STOPS.get(key)
    if pat is None:
        alts = [re.escape("\\" + hashes), re.escape(quotes + hashes)]
        if quotes == '"':
            alts.append("\n")
        pat = _STRING_STOPS[key] = re.compile("|".join(alts))
    return pat


def mask_code(text: str) -> str:
    """TEXT with comments and string-literal contents blanked (same length; line breaks and quote delimiters
    kept), so the parentheses, brackets and commas left are code.

    Handles nested block comments, multi-line and raw (`#"..."#`) strings, and strings inside `\\( ... )`
    interpolations.
    """
    if "//" not in text and "/*" not in text and '"' not in text:
        return text
    n = len(text)
    out: list[str] = []
    kept = 0

    def blank(start: int, end: int) -> None:
        nonlocal kept
        end = min(end, n)
        if end <= start:
            return
        out.append(text[kept:start])
        seg = text[start:end]
        out.append(" " * len(seg) if "\n" not in seg else _NON_NL.sub(" ", seg))
        kept = end

    def comment_end(i: int) -> int:
        if text.startswith("//", i):
            j = text.find("\n", i)
            return n if j < 0 else j
        depth, j = 1, i + 2
        while j < n and depth:
            m = _BLOCK_COMMENT_TOKEN.search(text, j)
            if m is None:
                return n
            depth += 1 if m.group(0) == "/*" else -1
            j = m.end()
        return j

    def string_end(hashes: str, quotes: str, j: int) -> tuple[int, int]:
        """(end of the contents, end of the closing delimiter) of the literal opened before J."""
        close, escape = quotes + hashes, "\\" + hashes
        escape_len = len(escape)
        close_len = len(close)
        stops = _string_stop_re(hashes, quotes)
        while j < n:
            m = stops.search(text, j)
            if m is None:
                return n, n
            j = m.start()
            if text.startswith(escape, j):
                if j + escape_len < n and text[j + escape_len] == "(":
                    j = interpolation_end(j + escape_len + 1)
                else:
                    j += escape_len + 1
            elif text.startswith(close, j):
                return j, j + close_len
            else:
                return j, j  # an unterminated one-line literal ends at its line break
        return n, n

    def interpolation_end(j: int) -> int:
        depth = 1
        while j < n and depth:
            m = _INTERP_TOKEN.search(text, j)
            if m is None:
                return n
            tok = m.group(0)
            if tok == "//" or tok == "/*":
                j = comment_end(m.start())
            elif tok == "(":
                depth += 1
                j = m.end()
            elif tok == ")":
                depth -= 1
                j = m.end()
            else:
                j = string_end(m.group(1), m.group(2), m.end())[1]
        return j

    i = 0
    while i < n:
        m = _MASK_OPEN.search(text, i)
        if m is None:
            break
        tok = m.group(0)
        if tok == "//" or tok == "/*":
            start = m.start()
            j = comment_end(start)
            blank(start, j)
            i = j
        else:
            contents, i = string_end(m.group(1), m.group(2), m.end())
            blank(m.end(), contents)
    out.append(text[kept:])
    return "".join(out)


def _closing(masked: str, opening: int) -> int:
    """The index of the `)` that closes the `(` at OPENING in MASKED, or len(MASKED) when none does."""
    depth = 0
    for k in range(opening, len(masked)):
        if masked[k] in "([{":
            depth += 1
        elif masked[k] in ")]}":
            depth -= 1
            if depth == 0:
                return k
    return len(masked)


def _arguments(masked: str, start: int, end: int) -> dict[str, tuple[int, int]]:
    """{label: (start, end) of its value} for the top-level labeled arguments in MASKED[START:END]."""
    args: dict[str, tuple[int, int]] = {}
    depth, segment = 0, start
    for k in range(start, end + 1):
        c = masked[k] if k < end else ","
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        elif c == "," and depth == 0:
            label = _ARGUMENT_LABEL.match(masked, segment, k)
            if label is not None:
                args.setdefault(label.group(1), (label.end(), k))
            segment = k + 1
    return args


def package_targets(manifest: str) -> list[Target]:
    """Every target of a Package.swift text, each read from its own call only.

    A target call is read by balanced parentheses in the manifest with comments and string contents
    masked, so a target with no swiftSettings is nonisolated by default (it never takes the next target's
    settings), and a `.target(name:)` dependency inside a target's call is not a target. A call whose name is
    not a plain string literal is skipped.
    """
    masked = mask_code(manifest)
    targets: list[Target] = []
    position = 0
    while (call := TARGET_CALL.search(masked, position)) is not None:
        end = _closing(masked, call.end() - 1)
        args = _arguments(masked, call.end(), end)
        position = end + 1

        def literal(label: str) -> str | None:
            if label not in args:
                return None
            start, stop = args[label]
            value = _PLAIN_LITERAL.fullmatch(manifest[start:stop].strip())
            return None if value is None else value.group(1)

        name = literal("name")
        if name is None:
            continue
        folder = literal("path") or f"{'Tests' if call.group(1) == 'testTarget' else 'Sources'}/{name}"
        settings = masked[slice(*args["swiftSettings"])] if "swiftSettings" in args else ""
        targets.append(Target(name, posixpath.normpath(folder), MAIN_SETTINGS.search(settings) is not None))
    return targets


def default_isolation(relative: str, targets: list[Target]) -> bool | None:
    """Whether the file at RELATIVE (relative to the package root, `/`-separated) is in a target that is main
    actor by default; None when no target's folder holds it. The deepest folder wins."""
    best: Target | None = None
    for target in targets:
        if relative.startswith(target.path + "/") and (best is None or len(target.path) > len(best.path)):
            best = target
    return None if best is None else best.main


def row_lines(lines: list[str], rows: list[Row]) -> tuple[dict[int, Row], list[Row]]:
    """({line index: the row that exempts it}, the rows whose match count is off): a row exempts the code lines
    (comment text dropped) that hold its site, and they must number its `lines` (1 unless the row says more)."""
    exempt: dict[int, Row] = {}
    stale: list[Row] = []
    if not rows:
        return exempt, stale
    code = [None if COMMENT_ONLY.match(raw) else code_part(raw) for raw in lines]
    for row in rows:
        matches = [index for index, text in enumerate(code) if text is not None and row.site in text]
        if len(matches) == row.lines:
            for index in matches:
                exempt.setdefault(index, row)
        else:
            stale.append(row)
    return exempt, stale


def strip(line: str) -> str:
    code = STRING_LITERAL.sub('""', line) if '"' in line else line
    return code.split("//", 1)[0] if "//" in code else code


_PAREN_BRACE = re.compile(r"[(){}]")


def main_actor_lines(lines: list[str], default_main: bool, *, text: str | None = None) -> list[bool]:
    """Whether each line is main-actor code, by lexical scope (brace depth).

    The innermost enclosing `nonisolated` / `@concurrent` declaration, `actor`,
    `Task.detached` or global-queue closure makes a scope off-main; an
    `@MainActor` declaration makes it main; otherwise the target default holds.
    """
    if text is not None:
        if default_main:
            if (
                "nonisolated" not in text
                and "@concurrent" not in text
                and "actor" not in text
                and "Task.detached" not in text
                and "DispatchQueue" not in text
                and "mayBlock:" not in text
            ):
                return [True] * len(lines)
        else:
            if "@MainActor" not in text:
                return [False] * len(lines)
    result: list[bool] = []
    stack: list[tuple[int, bool]] = []
    depth = 0
    pending: bool | None = None  # isolation of a declaration whose `{` has not opened yet
    # Parenthesis depth, and its value where `pending` was set: a `{` inside the declaration's own parentheses (a
    # default closure argument, `stillWanted: () -> Bool = { true }`) is not the body and leaves `pending` alone.
    parens = 0
    pending_parens = 0
    for raw in lines:
        if COMMENT_ONLY.match(raw):
            result.append(stack[-1][1] if stack else default_main)
            continue
        code = strip(raw)
        if OFF_MAIN.search(code):
            # A closure-taking call (`Task.detached(operation: { ... })`) is off-main at its first `{`, in parentheses
            # or not; only a declaration's `{` must sit outside its own parentheses.
            pending, pending_parens = False, (sys.maxsize if OFF_MAIN_CALL.search(code) else parens)
        elif MAIN.search(code):
            # `{ @MainActor in` is a closure, main at its own `{` even inside parentheses.
            pending, pending_parens = True, (sys.maxsize if MAIN_CLOSURE.search(code) else parens)
        main = stack[-1][1] if stack else default_main
        result.append(main if pending is None else pending)
        skipped = False  # a `{` inside the declaration's own parentheses was passed over on this line
        for tok in _PAREN_BRACE.finditer(code):
            char = tok.group(0)
            if char == "(":
                parens += 1
            elif char == ")":
                parens = max(parens - 1, 0)
            elif char == "{":
                depth += 1
                if pending is not None and parens <= pending_parens:
                    stack.append((depth, pending))
                    pending = None
                elif pending is not None:
                    skipped = True
            else:
                while stack and stack[-1][0] >= depth:
                    stack.pop()
                depth -= 1
        # A declaration whose only `{` sat in its own parentheses and whose parentheses closed on this line
        # (`nonisolated let m = Mutex<() -> Bool>({ true })`) has no body: its isolation ends with the line, so it
        # never reaches the next declaration's body.
        if skipped and pending is not None and parens <= pending_parens and not code.rstrip().endswith((",", "(", "->")):
            pending = None
        # An attribute line, or a declaration header split over lines, carries
        # its isolation to the `{` that opens the body; anything else drops it.
        if pending is not None and "{" not in code and not ATTRIBUTE_ONLY.match(code):
            if not code.rstrip().endswith((",", "(", "->")) and not DECL_KEYWORD.search(code):
                pending = None
    return result


ATTRIBUTE_ONLY = re.compile(r"^\s*((@\w+(\([^)]*\))?|nonisolated)\s*)+$")
DECL_KEYWORD = re.compile(r"\b(func|init|var|class|struct|enum|extension|actor)\b")


_PER_RULE_NEEDLES: dict[str, tuple[str, ...]] = {
    "line split of a whole input": (".components(separatedBy:", ".split(", ".enumerateLines"),
    "regular expression": ("NSRegularExpression(", "Regex", "#/", ".matches(in:", ".firstMatch(of:", ".wholeMatch(of:"),
    "JSON / property-list decode": ("JSONDecoder()", "JSONSerialization.jsonObject(", "PropertyListDecoder()", "PropertyListSerialization.propertyList("),
    "JSON / property-list encode": ("JSONSerialization.data(", "JSONEncoder()", "PropertyListEncoder()", "PropertyListSerialization.data("),
    "JSON encode with sorted keys": (".sortedKeys",),
    "directory walk": (".enumerator(", ".contentsOfDirectory(", ".subpathsOfDirectory(", ".subpaths("),
    "process launch": ("Process()", "posix_spawn("),
    "keychain call (securityd IPC; can wait on a prompt)": ("SecItem", "SecKeychain"),
    "trust evaluation (can fetch revocation over the network)": ("SecTrustEvaluate",),
    "Accessibility IPC (waits up to 6 s on an app that does not answer)": ("AXUIElement",),
    "window-server list query (CGWindowList*)": ("CGWindowList",),
    "DNS lookup": ("getaddrinfo(", "gethostbyname", "getnameinfo(", "CFHostStartInfoResolution("),
    "child wait (waitpid blocks until the child exits)": ("waitpid(", "wait4(", "waitid("),
    "fsync (waits for the disk)": ("fsync(", "F_FULLFSYNC", "F_BARRIERFSYNC"),
    "SQLite statement": ("sqlite3_",),
    "synchronous file write or file-system change": (
        ".write(to", ".blockingWrite(to:",
        ".createDirectory(", ".removeItem(", ".moveItem(", ".copyItem(", ".linkItem(",
        ".replaceItemAt(", ".trashItem(", ".createFile(", ".createSymbolicLink(", ".setAttributes(",
    ),
}
_RULE_NEEDLE_LIST = [(name, rx, _PER_RULE_NEEDLES.get(name)) for name, rx in RULES]
_SCAN_NEEDLES = (
    ".range(of:", ".firstRange(of:", ".firstIndex(of:", ".lastIndex(of:",
    ".index(after:", ".index(", ".components(separatedBy:", ".distance(from:",
    ".hasPrefix(", '.contains("',
)
_LOOP_MULTILINE = re.compile(LOOP.pattern, re.M)


_ALL_TRIGGER_NEEDLES_B = tuple(sorted({
    b"main-actor-ok",
    b"@MainActor",
    b"while",
    b"repeat",
    *(n.encode("ascii") for needles in _PER_RULE_NEEDLES.values() for n in needles),
}))
_KNOWN_TRIGGER_NEEDLES_B = frozenset((
    b"main-actor-ok", b"@MainActor", b"while", b"repeat",
    b".components(separatedBy:", b".split(", b".enumerateLines",
    b"NSRegularExpression(", b"Regex", b"#/", b".matches(in:", b".firstMatch(of:", b".wholeMatch(of:",
    b"JSONDecoder()", b"JSONSerialization.jsonObject(", b"JSONSerialization.data(", b"JSONEncoder()",
    b"PropertyListDecoder()", b"PropertyListSerialization.propertyList(",
    b"PropertyListEncoder()", b"PropertyListSerialization.data(",
    b".sortedKeys",
    b".enumerator(", b".contentsOfDirectory(", b".subpathsOfDirectory(", b".subpaths(",
    b"Process()", b"posix_spawn(",
    b"SecItem", b"SecKeychain", b"SecTrustEvaluate",
    b"AXUIElement", b"CGWindowList",
    b"getaddrinfo(", b"gethostbyname", b"getnameinfo(", b"CFHostStartInfoResolution(",
    b"waitpid(", b"wait4(", b"waitid(",
    b"fsync(", b"F_FULLFSYNC", b"F_BARRIERFSYNC",
    b"sqlite3_",
    b".write(to", b".blockingWrite(to:",
    b".createDirectory(", b".removeItem(", b".moveItem(", b".copyItem(", b".linkItem(",
    b".replaceItemAt(", b".trashItem(", b".createFile(", b".createSymbolicLink(", b".setAttributes(",
))
_ALL_RULES_COVERED = all(_PER_RULE_NEEDLES.get(name) is not None for name, _ in RULES)
_USE_FAST_TRIGGER_B = _ALL_RULES_COVERED and _KNOWN_TRIGGER_NEEDLES_B.issuperset(_ALL_TRIGGER_NEEDLES_B)
_ALL_TRIGGER_RE_B = (
    None
    if _USE_FAST_TRIGGER_B
    else (re.compile(b"|".join(re.escape(n) for n in _ALL_TRIGGER_NEEDLES_B)) if _ALL_RULES_COVERED else None)
)


def _has_scan_needle_b(raw_b: bytes) -> bool:
    return (
        b".range(of:" in raw_b
        or b".firstRange(of:" in raw_b
        or b".firstIndex(of:" in raw_b
        or b".lastIndex(of:" in raw_b
        or b".index(" in raw_b
        or b".components(separatedBy:" in raw_b
        or b".distance(from:" in raw_b
        or b".hasPrefix(" in raw_b
        or b'.contains("' in raw_b
    )


def _has_trigger_b(raw_b: bytes) -> bool:
    """Factored C-fastsearch check covering every rule, inline exemption, MainActor-Task, and loop-scan trigger."""
    if b"main-actor-ok" in raw_b:
        return True
    if b"@MainActor" in raw_b and b"Task" in raw_b:
        return True
    if (b"while" in raw_b or b"repeat" in raw_b) and _has_scan_needle_b(raw_b):
        return True
    if b".split(" in raw_b or b".components(separatedBy:" in raw_b or b".enumerateLines" in raw_b:
        return True
    if b"JSON" in raw_b:
        if (
            b"JSONDecoder()" in raw_b
            or b"JSONEncoder()" in raw_b
            or b"JSONSerialization.jsonObject(" in raw_b
            or b"JSONSerialization.data(" in raw_b
        ):
            return True
    if b"PropertyList" in raw_b:
        if (
            b"PropertyListDecoder()" in raw_b
            or b"PropertyListEncoder()" in raw_b
            or b"PropertyListSerialization.propertyList(" in raw_b
            or b"PropertyListSerialization.data(" in raw_b
        ):
            return True
    if b"Regex" in raw_b or b"#/" in raw_b or b"NSRegularExpression(" in raw_b or b".matches(in:" in raw_b:
        return True
    if b"Match(of:" in raw_b and (b".firstMatch(of:" in raw_b or b".wholeMatch(of:" in raw_b):
        return True
    if b"Item(" in raw_b:
        if (
            b".removeItem(" in raw_b
            or b".moveItem(" in raw_b
            or b".copyItem(" in raw_b
            or b".linkItem(" in raw_b
            or b".trashItem(" in raw_b
        ):
            return True
    if b".create" in raw_b:
        if b".createDirectory(" in raw_b or b".createFile(" in raw_b or b".createSymbolicLink(" in raw_b:
            return True
    if b"OfDirectory(" in raw_b and (b".contentsOfDirectory(" in raw_b or b".subpathsOfDirectory(" in raw_b):
        return True
    if b"Sec" in raw_b and (b"SecItem" in raw_b or b"SecKeychain" in raw_b or b"SecTrustEvaluate" in raw_b):
        return True
    if b"wait" in raw_b and (b"waitpid(" in raw_b or b"wait4(" in raw_b or b"waitid(" in raw_b):
        return True
    if b"FSYNC" in raw_b and (b"F_FULLFSYNC" in raw_b or b"F_BARRIERFSYNC" in raw_b):
        return True
    return (
        b".sortedKeys" in raw_b
        or b".enumerator(" in raw_b
        or b".subpaths(" in raw_b
        or b"Process()" in raw_b
        or b"posix_spawn(" in raw_b
        or b"AXUIElement" in raw_b
        or b"CGWindowList" in raw_b
        or b"getaddrinfo(" in raw_b
        or b"gethostbyname" in raw_b
        or b"getnameinfo(" in raw_b
        or b"CFHostStartInfoResolution(" in raw_b
        or b"fsync(" in raw_b
        or b"sqlite3_" in raw_b
        or b".write(to" in raw_b
        or b".blockingWrite(to:" in raw_b
        or b".replaceItemAt(" in raw_b
        or b".setAttributes(" in raw_b
    )


def scan_file(path: str, default_main: bool, rows: list[Row] | None = None) -> list[tuple[int, str, str]]:
    """(line number, rule, source line) for every main-actor hit; ROWS are the file's exemption rows."""
    with open(path, "rb") as handle:
        raw_b = handle.read()
    if not rows:
        if _USE_FAST_TRIGGER_B:
            if not _has_trigger_b(raw_b):
                return []
        elif _ALL_TRIGGER_RE_B is not None and _ALL_TRIGGER_RE_B.search(raw_b) is None:
            return []
    text = raw_b.decode("utf-8", errors="replace")
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    has_inline = "main-actor-ok" in text
    has_main_task = "Task" in text and "@MainActor" in text
    active_rules = [
        (name, rx)
        for name, rx, needles in _RULE_NEEDLE_LIST
        if (needles is None or any(n in text for n in needles)) and rx.search(text)
    ]
    has_loop_scan = (
        ("while" in text or "repeat" in text)
        and any(n in text for n in _SCAN_NEEDLES)
        and bool(_LOOP_MULTILINE.search(text))
        and bool(SCAN.search(text))
    )
    if not rows and not has_inline and not has_main_task and not active_rules and not has_loop_scan:
        return []
    lines = text.split("\n")
    exempt, stale = row_lines(lines, rows or [])
    hits: list[tuple[int, str, str]] = []
    # Any isolation: the callback itself may run anywhere; the Task lands on main.
    if has_main_task:
        for index, raw in enumerate(lines):
            if "Task" not in raw or "@MainActor" not in raw:
                continue
            if COMMENT_ONLY.match(raw) or index in exempt or not MAIN_TASK.search(strip(raw)):
                continue
            window = lines[max(0, index - PER_LINE_WINDOW):index + 1]
            if any(PER_LINE_CALLBACK.search(strip(line)) for line in window):
                hits.append((index + 1, PER_LINE_RULE, raw.strip()))
    if has_inline:
        for index, raw in enumerate(lines):
            if "main-actor-ok" in raw and INLINE.search(raw):
                hits.append((index + 1, INLINE_RULE, raw.strip()))
    for index, row in sorted(exempt.items()):
        if not row.typed:
            hits.append((index + 1, UNTYPED_RULE, lines[index].strip()))
    for row in stale:
        hits.append((0, STALE_RULE, row.site))
    if not active_rules and not has_loop_scan:
        return hits
    main_lines = main_actor_lines(lines, default_main, text=text)
    loop_until, loop_open = -1, None
    for index, raw in enumerate(lines):
        if COMMENT_ONLY.match(raw) or not main_lines[index] or index in exempt:
            continue
        code = strip(raw)
        for name, rx in active_rules:
            if rx.search(raw if name == "line split of a whole input" else code):
                hits.append((index + 1, name, raw.strip()))
        if has_loop_scan:
            loop = LOOP.search(code)
            if loop:
                loop_until = index + LOOP_WINDOW
                loop_open = None  # the body's open braces, from the loop's own `{` on
            if index <= loop_until and SCAN.search(raw):
                hits.append((index + 1, LOOP_RULE, raw.strip()))
                loop_until = -1
            if index <= loop_until:
                body = code[loop.start(2):] if loop else code
                if loop_open is not None or "{" in body:
                    loop_open = (loop_open or 0) + body.count("{") - body.count("}")
                    if loop_open <= 0:
                        loop_until = -1
    return hits


def changed_files(root: str, spec: str) -> set[str] | None:
    """The repo-relative files of `git diff BASE TIP` for --changed-range, or None: read every file."""
    base, sep, tip = spec.partition("..")
    if not sep or not base or not tip:
        raise SystemExit(f"check-main-actor-work: --changed-range wants BASE..TIP, not {spec!r}")
    out = subprocess.run(["git", "-C", root, "diff", "--name-only", "--no-renames", "-z", base, tip],
                         capture_output=True, check=True).stdout.decode("utf-8", "replace")
    paths = {p for p in out.split("\0") if p}
    whole = {f"{PACKAGE}/Package.swift", BASELINE, EXEMPTIONS, "scripts/cmux-next/check-main-actor-work.py"}
    return None if paths & whole else paths


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    """Yield a bounded fork pool, closing/joining on normal exit and terminating/joining on BaseException."""
    if workers < 2 or not hasattr(os, "fork"):
        yield None
        return
    try:
        pool = multiprocessing.get_context("fork").Pool(processes=workers)
    except (OSError, ValueError):
        yield None
        return
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    else:
        pool.close()
        pool.join()


_MAIN_ACTOR_WORK: list[tuple[str, str, bool, list[Row] | None]] | None = None


def _scan_main_actor_slice(bounds: tuple[int, int]) -> list[tuple[str, list[tuple[int, str, str]]]]:
    assert _MAIN_ACTOR_WORK is not None
    return _scan_main_actor_chunk(_MAIN_ACTOR_WORK[bounds[0]:bounds[1]])


def _scan_main_actor_chunk(
    items: list[tuple[str, str, bool, list[Row] | None]],
) -> list[tuple[str, list[tuple[int, str, str]]]]:
    out: list[tuple[str, list[tuple[int, str, str]]]] = []
    for path, relative, default_main, file_rows in items:
        file_hits = scan_file(path, default_main, file_rows)
        if file_hits:
            out.append((relative, file_hits))
    return out


def collect(root: str, only: set[str] | None = None) -> dict[str, dict[str, list[tuple[int, str]]]]:
    global _MAIN_ACTOR_WORK
    package_root = os.path.join(root, PACKAGE)
    sources = os.path.join(package_root, "Sources")
    with open(os.path.join(package_root, "Package.swift"), encoding="utf-8") as handle:
        targets = package_targets(handle.read())
    rows = load_exemptions(root)
    result: dict[str, dict[str, list[tuple[int, str]]]] = {}
    seen: set[str] = set()
    root_prefix = root.rstrip(os.sep) + os.sep
    root_plen = len(root_prefix)
    pkg_prefix = package_root.rstrip(os.sep) + os.sep
    pkg_plen = len(pkg_prefix)
    work: list[tuple[str, str, bool, list[Row] | None]] = []
    if os.path.isdir(sources):
        stack = [sources]
        while stack:
            dirpath = stack.pop()
            subdirs: list[tuple[str, str]] = []
            swift_entries: list[tuple[str, str]] = []
            try:
                with os.scandir(dirpath) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            is_dir = entry.is_dir(follow_symlinks=True)
                        except OSError:
                            continue
                        if is_dir:
                            if not entry.is_symlink():
                                subdirs.append((name, entry.path))
                            continue
                        if not name.endswith(".swift"):
                            continue
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        swift_entries.append((name, entry.path))
            except OSError:
                continue
            subdirs.sort(reverse=True)
            stack.extend(p for _, p in subdirs)
            if not swift_entries:
                continue
            swift_entries.sort()
            dir_in_pkg = (
                dirpath[pkg_plen:].replace(os.sep, "/")
                if dirpath.startswith(pkg_prefix)
                else os.path.relpath(dirpath, package_root).replace(os.sep, "/")
            )
            dir_default_main = default_isolation(dir_in_pkg + "/", targets) is True
            for _, path in swift_entries:
                relative = (
                    path[root_plen:].replace(os.sep, "/")
                    if path.startswith(root_prefix)
                    else os.path.relpath(path, root).replace(os.sep, "/")
                )
                if only is not None and relative not in only:
                    continue
                seen.add(relative)
                work.append((path, relative, dir_default_main, rows.get(relative)))
    workers = min(os.cpu_count() or 1, 8)
    if (
        len(work) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_main_actor_slice", None) is _scan_main_actor_slice
    ):
        chunk_size = max(128, (len(work) + workers * 2 - 1) // (workers * 2))
        bounds = [(i, min(i + chunk_size, len(work))) for i in range(0, len(work), chunk_size)]
        prev_work = _MAIN_ACTOR_WORK
        _MAIN_ACTOR_WORK = work
        try:
            with _managed_fork_pool(workers) as pool:
                if pool is not None:
                    for batch in pool.map(_scan_main_actor_slice, bounds):
                        for relative, file_hits in batch:
                            for line, rule, text in file_hits:
                                result.setdefault(relative, {}).setdefault(rule, []).append((line, text))
                    work = []
        finally:
            _MAIN_ACTOR_WORK = prev_work
    for relative, file_hits in _scan_main_actor_chunk(work):
        for line, rule, text in file_hits:
            result.setdefault(relative, {}).setdefault(rule, []).append((line, text))
    # A row for a file that is gone is stale too.
    for relative, file_rows in rows.items():
        if relative not in seen and (only is None or relative in only):
            for row in file_rows:
                result.setdefault(relative, {}).setdefault(STALE_RULE, []).append((0, row.site))
    return result


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=None)
    parser.add_argument("--update-baseline", action="store_true")
    parser.add_argument("--list", action="store_true", help="print every hit, not only the ratchet result")
    parser.add_argument("--changed-range", metavar="BASE..TIP", help="read only the files `git diff BASE TIP` names")
    args = parser.parse_args()
    if args.changed_range and args.update_baseline:
        parser.error("--changed-range judges a change's files; the baseline is written from every file")
    root = args.root or subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True,
                                       check=True).stdout.strip()
    only = changed_files(root, args.changed_range) if args.changed_range else None
    if args.changed_range:
        print(f"check-main-actor-work: {args.changed_range}: "
              + ("Package.swift, the script or its baseline changed: every file" if only is None else
                 f"{sum(p.startswith(PACKAGE + '/Sources/') and p.endswith('.swift') for p in only)} changed Sources file(s)"))
    hits = collect(root, only)
    counts = {f: {r: len(v) for r, v in rules.items()} for f, rules in sorted(hits.items())}
    baseline_path = os.path.join(root, BASELINE)
    if args.update_baseline:
        with open(baseline_path, "w", encoding="utf-8") as handle:
            json.dump(counts, handle, indent=1, sort_keys=True)
            handle.write("\n")
        total = sum(sum(r.values()) for r in counts.values())
        print(f"check-main-actor-work: baseline written ({total} hits in {len(counts)} files)")
        return 0
    if args.list:
        for f, rules in sorted(hits.items()):
            for rule, items in sorted(rules.items()):
                for line, text in items:
                    print(f"{f}:{line}: {rule}: {text}")
    baseline: dict[str, dict[str, int]] = {}
    if os.path.exists(baseline_path):
        with open(baseline_path, encoding="utf-8") as handle:
            baseline = json.load(handle)
    failures = 0
    lowered = 0
    for f, rules in counts.items():
        for rule, count in rules.items():
            allowed_count = baseline.get(f, {}).get(rule, 0)
            if count > allowed_count:
                failures += 1
                print(f"main-actor-work violation: {f}: {rule}: {count} hit(s), baseline {allowed_count}")
                for line, text in hits[f][rule]:
                    print(f"    {f}:{line}: {text}")
    for f, rules in baseline.items():
        if only is not None and f not in only:
            continue
        for rule, allowed_count in rules.items():
            if counts.get(f, {}).get(rule, 0) < allowed_count:
                lowered += 1
    if failures:
        print(f"check-main-actor-work: {failures} violation(s): new main-actor hot spots. Move the work off the main actor "
              "(nonisolated type, @concurrent function, actor, or the Rust daemon). Only work on an AppKit or Core "
              f"Animation object stays, as a row in {EXEMPTIONS} with the ui_type it touches (a CODEOWNERS review); "
              "\"the input is small\" is no reason.")
        return 1
    if lowered:
        print(f"check-main-actor-work: ok; {lowered} count(s) fell below the baseline: run "
              "scripts/cmux-next/check-main-actor-work.py --update-baseline and commit it.")
        return 0
    print("check-main-actor-work: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
