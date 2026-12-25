#!/usr/bin/env python3
# Reads (scripts/ci/guard_step_inputs.py; check_pool_affected.py --verify --match check-bridge-on-main.py holds it):
# guard-inputs: Packages/macOS/CmuxNext/Sources/**/*.swift Packages/**/*.h cmux-tui/crates/**/*.h
"""Ratchet for synchronous Rust bridge calls where they cost the most in CmuxNext.

Leo, 2026-11-27: "can u guys take this thread: https://manaflow-workspace.slack.com/archives/C0CG8V89NER/p1795759419492319".
The thread: cmux#59531 made `ChiefMascotPicks.picked` JSON-encode the whole settings file (`fileRoot`, 157 KB)
for a Rust `welcome.*` op, and the sidebar asked it per Chief per row in `SidebarRowFeed.flush`: 2 to 6 s on the
main thread at 1,100 workspaces. Each half of that is a rule here; check-main-actor-work.py cannot see either,
because the encode sits behind a `nonisolated` wrapper (`welcomeRule`) several calls away from the row.

Rules (grep level, by name; the scope tracking and masking are check-main-actor-work.py's):

1. "sync Rust bridge call in row, frame or body code": a call, in row code, of a declaration that reaches a
   synchronous Rust bridge call (HomeRules.call, HomeRust.call, welcomeRule, dockRule, the cmux_*_call FFI
   symbols, CloudStartCore/CloudMachineRules/CloudMoveCore.call, LaunchSnapshot.rule) directly or through other
   declarations, followed by name to a fixed point. Row code: a SwiftUI `var body`, a `ForEach` and its
   closure, a row, cell, flush, draw or layout function (ROW_FUNC), and a closure passed as a per-row argument
   (ROW_CLOSURE, such as `chiefAvatar:`). Cost there is calls times rows times frames: compute it once per
   change, off the main actor or in Rust over all rows in one call, and read a Swift cache in the row.
2. "whole settings file (fileRoot) over the bridge": a bare `fileRoot` (not subscripted, not `.value(at:)`)
   passed to a declaration that hands that parameter on bare, through any number of calls, as a field of a Rust
   bridge request. Send only the keys the rule reads.

A name declared AMBIGUOUS_AT times or more, or one the standard library also declares (NOT_FOLLOWED), is not followed, so a common name does not
spread reach to every caller; such a call is missed, not flagged. Nor is an unqualified call to a parameter of the
declaration that makes it, or of one it nests in (a closure argument such as `limits: (Int) -> Bool`), followed or
flagged: it calls what the caller passed.

A reviewed exception carries `// bridge-ok: <reason>` on the line or in the comment block directly above.
The check is a ratchet like check-main-actor-work.py: scripts/cmux-next/bridge-on-main-baseline.json holds the
per-file, per-rule counts of origin/feat-cmux-next; above fails, below is a note (lower it with
`--update-baseline`), so a fix never waits on this file.

Usage: scripts/cmux-next/check-bridge-on-main.py [--root <repo>] [--update-baseline] [--list] [--why]
"""

from __future__ import annotations

import argparse
import bisect
import importlib.util
import json
import os
import re
import subprocess
import sys
import threading
from typing import NamedTuple

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("check_main_actor_work", os.path.join(HERE, "check-main-actor-work.py"))
assert _spec and _spec.loader
_work = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_work)

# Comments and string-literal contents, for a regex mask: check-main-actor-work.py's mask_code is exact (nested
# comments, strings inside interpolations) but walks characters in Python, 150 s over CmuxNext's 50 MB; this is
# one regex pass. An interpolation holding a quote can unmask a few characters of a string; at grep level that
# only adds or drops a token.
_MASKED = re.compile(r'//[^\n]*|/\*.*?\*/|(?P<h>#+)"(?:"")?.*?(?:"")?"(?P=h)|"""(?:\\.|[^\\])*?"""|"(?:\\.|[^"\\\n])*"', re.S)
_NOT_NEWLINE = re.compile(r"[^\n]")


def _blank(m: re.Match) -> str:
    text = m.group()
    if text.startswith("/"):
        return " " * len(text) if "\n" not in text else _NOT_NEWLINE.sub(" ", text)
    quote = text.index('"')
    tail = len(text) - text.rindex('"')
    inner = text[quote + 1:len(text) - tail]
    blanked = " " * len(inner) if "\n" not in inner else _NOT_NEWLINE.sub(" ", inner)
    return text[:quote + 1] + blanked + text[len(text) - tail:]


_MASKED_SIMPLE = re.compile(r'//[^\n]*|"(?:\\.|[^"\\\n])*"', re.S)


def _blank_simple(m: re.Match) -> str:
    text = m.group()
    if text[0] == "/":
        return " " * len(text)
    if "\n" not in text:
        return '"' + " " * (len(text) - 2) + '"'
    return '"' + _NOT_NEWLINE.sub(" ", text[1:-1]) + '"'


def mask_code(text: str) -> str:
    """TEXT with comments and string contents blanked, same length and line breaks."""
    if "/" not in text and '"' not in text:
        return text
    if "/*" not in text and '#"' not in text and '"""' not in text:
        return _MASKED_SIMPLE.sub(_blank_simple, text)
    return _MASKED.sub(_blank, text)


PACKAGE = "Packages/macOS/CmuxNext"
BASELINE = "scripts/cmux-next/bridge-on-main-baseline.json"
ROW_RULE = "sync Rust bridge call in row, frame or body code"
FILE_RULE = "whole settings file (fileRoot) over the bridge"

# A synchronous call into Rust: each encodes its request as JSON, crosses the FFI and decodes the reply.
SEED = re.compile(r"\bHomeRules\.call(Data)?\s*\(|\bHomeRust\.call\s*\(|(?<![\w.])welcomeRule\s*\(|(?<![\w.])dockRule\s*\("
                  r"|\bcmux_\w+_(call|apply)\s*\(|\b(CloudStartCore|CloudMachineRules|CloudMoveCore)\(\)\.call(Data)?\s*\("
                  r"|\bLaunchSnapshot\.rule\s*\(")
BASE_SEED = SEED
SEED_NAME = "Rust bridge"

# Every other synchronous FFI call that crosses a serialized payload (bytes or a C string in, or a C string out):
# read from the crates' C headers, so a new `cmux_*` export is covered the day it lands (the brief, 2026-11-27:
# "ban synchronous Rust FFI calls in sidebar row and flush code paths"). Scalar calls (`cmux_motion_ease(curve, t)`)
# and the `_free` / `_abi_version` helpers stay out: they cost nanoseconds.
FFI_HEADERS = ("cmux-tui/crates", "Packages")
_C_COMMENT = re.compile(r"/\*.*?\*/|//[^\n]*", re.S)
_C_DECL = re.compile(r"(?P<ret>[A-Za-z_][\w \t*]*?)\b(?P<name>cmux_\w+)\s*\((?P<params>[^;{}()]*)\)\s*;")
_PAYLOAD = re.compile(r"\bchar\s*\*|\buint8_t\s*\*|\bvoid\s*\*\s*\w*\s*,\s*size_t\b")
_CHEAP = re.compile(r"_(free|abi_version|version)$")


def payload_ffi(root: str) -> list[str]:
    """Names of the `cmux_*` C functions whose declarations pass a payload, from the tracked headers."""
    out = subprocess.run(["git", "-C", root, "ls-files", "--", *(f"{d}/*.h" for d in FFI_HEADERS)],
                         capture_output=True, text=True)
    names: set[str] = set()
    for rel in out.stdout.split():
        if "/vendor/" in rel or "/Tests/" in rel:
            continue
        try:
            with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as handle:
                text = _C_COMMENT.sub(" ", handle.read())
        except OSError:
            continue
        for m in _C_DECL.finditer(text):
            if _CHEAP.search(m.group("name")):
                continue
            if _PAYLOAD.search(m.group("params")) or "char" in m.group("ret") and "*" in m.group("ret"):
                names.add(m.group("name"))
    return sorted(names)


_SEED_NEEDLES = (
    "HomeRules", "HomeRust", "welcomeRule", "dockRule", "cmux_",
    "CloudStartCore", "CloudMachineRules", "CloudMoveCore", "LaunchSnapshot",
)
_KNOWN_SEEDS: set[re.Pattern[str]] = {BASE_SEED}


def _seed_spans(s: Source, cache: dict[str, tuple[list[int], list[int]]] | None = None) -> tuple[list[int], list[int]]:
    if cache is not None:
        cached = cache.get(s.path)
        if cached is not None:
            return cached
    if SEED in _KNOWN_SEEDS and not any(needle in s.masked for needle in _SEED_NEEDLES):
        res: tuple[list[int], list[int]] = ([], [])
    else:
        starts: list[int] = []
        ends: list[int] = []
        for m in SEED.finditer(s.masked):
            starts.append(m.start())
            ends.append(m.end())
        res = (starts, ends)
    if cache is not None:
        cache[s.path] = res
    return res


def _has_seed_in(
    s: Source,
    start: int,
    end: int,
    seed_cache: dict[str, tuple[list[int], list[int]]] | None = None,
) -> bool:
    starts, ends = _seed_spans(s, seed_cache)
    if not starts:
        return False
    idx = bisect.bisect_left(starts, start)
    return idx < len(starts) and ends[idx] <= end


def extend_seed(root: str) -> None:
    """Add the headers' payload FFI calls to SEED (once per run)."""
    global SEED
    names = payload_ffi(root)
    SEED = BASE_SEED if not names else re.compile(
        BASE_SEED.pattern + r"|(?<![\w.])(" + "|".join(map(re.escape, names)) + r")\s*\(")
    _KNOWN_SEEDS.add(SEED)


ALLOW = re.compile(r"//\s*bridge-ok:\s*\S")
COMMENT_ONLY = re.compile(r"^\s*(//|\*|/\*)")
DECL = re.compile(r"(?<![\w.])(func\s+(?P<func>[A-Za-z_]\w*)|var\s+(?P<var>[A-Za-z_]\w*)\s*:|subscript\s*(?=\())")
# Row, frame and per-row code: functions by name, and closures by argument label.
ROW_FUNC = re.compile(r"^(flush\w*|passSections|laneRowSource|rowSource|rows?|row\w*For|make(Row|Cell)\w*|cell\w*|draw|layout"
                      r"|updateNSView|updateUIView|tableView|outlineView|collectionView)$")
ROW_CLOSURE = re.compile(r"\b(chiefAvatar|rowSource|row|rows|cell|avatar)\s*:\s*\{")
BODY_VAR = re.compile(r"(?<![\w.])var\s+body\s*:\s*some\s+View\b")
FOR_EACH = re.compile(r"\bForEach\s*\(")
# A view's event handlers: they run once per tap, key or submit, not per frame or row, so a bridge call in one
# inside row, frame or body code is not counted (`Button(...) { ... }`, `.onTapGesture(count: 2) { ... }`,
# `action: { ... }`, and an AppKit view's handler property `row.onPress = { ... }`, which a row builder sets once and
# the view calls per press).
ACTION_CALL = re.compile(r"(?<![\w.])Button\b|\.(onTapGesture|onLongPressGesture|onSubmit|onKeyPress|onDelete|onMove|onCommand)\b"
                         r"|\b(action|primaryAction)\s*:\s*(?=\{)"
                         r"|\.on(Press|Click|Tap|Activate)\s*=\s*(?=\{)")
FILE_ROOT = re.compile(r"\bfileRoot\b(?!\s*[?!]?\s*(\[|\.value\b|\.objectValue\b))")
AMBIGUOUS_AT = 3
NOT_FOLLOWED = {"body", "init", "call", "callData", "description", "id", "value", "hash", "encode", "decode", "map", "flatMap",
                "compactMap", "filter", "reduce", "sorted", "sort", "first", "last", "contains", "append", "insert", "remove",
                "removeValue", "removeAll", "joined", "split", "compare", "min", "max", "index", "forEach", "count", "prefix",
                "suffix", "dropFirst", "dropLast", "union", "subtract", "merge", "updateValue", "send", "yield", "finish",
                "withUnsafeBytes", "withCString", "withLock", "run", "start", "stop", "cancel", "update", "load", "save", "read",
                "write", "observe", "apply", "make", "resolve", "string", "data", "object", "array", "number", "bool", "values",
                "keys", "key", "name", "jsonObject", "decoded", "encoded", "text", "label", "title", "url", "path", "error", "result", "state", "event", "unknown",
                # Dispatch sources, operation queues and URLSession tasks declare these: `writeSource?.suspend()` in
                # ControlConnection.flush is not PaneController.suspend (2026-12-14).
                "suspend", "resume"}


class Decl(NamedTuple):
    file: str
    name: str
    kind: str  # func, var, subscript
    start: int  # offset of the declaration keyword
    open: int  # offset of its body's `{`
    end: int  # offset of its body's `}`
    params: list  # [(label, local name, type text)]


def _match_brace(masked: str, opening: int) -> int:
    depth = 0
    for k in range(opening, len(masked)):
        c = masked[k]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return k
    return len(masked)


def _params(signature: str) -> list:
    """[(label, local, type)] of a function signature's top-level parameter list."""
    open_ = signature.find("(")
    if open_ < 0:
        return []
    depth, segment, out = 0, open_ + 1, []
    for k in range(open_, len(signature)):
        c = signature[k]
        if c in "([<":
            depth += 1
        # A closure type's `->` closes nothing: counted, it cut the list at the first closure parameter.
        elif c in ")]>" and not (c == ">" and signature[k - 1] == "-"):
            depth -= 1
            if depth == 0 and c == ")":
                parts = [signature[segment:k]]
                break
        if c == "," and depth == 1:
            out.append(signature[segment:k])
            segment = k + 1
    else:
        return []
    raw = out + parts
    params = []
    for item in raw:
        if ":" not in item:
            continue
        names, typ = item.split(":", 1)
        words = names.replace("inout", "").split()
        if not words:
            continue
        label, local = (words[0], words[1]) if len(words) > 1 else (words[0], words[0])
        params.append((label, local, typ.strip()))
    return params


BRACKET = re.compile(r"[()\[\]{}]")
SIGNATURE_STOP = re.compile(r"[()\[\]{}=]|\n(?=\s*(?:@\w+\s*)*(?:(?:public|private|internal|fileprivate|open|static|final|override"
                            r"|nonisolated|mutating|class)\s+)*(?:func|var|let|init|case|subscript|struct|enum|class)\b)")


def brace_map(masked: str) -> dict[int, int]:
    """{offset of each `{`, `(` or `[`: offset of its closer} of MASKED, in one pass."""
    out, stack = {}, []
    for m in BRACKET.finditer(masked):
        c = m.group()
        if c in "({[":
            stack.append(m.start())
        elif stack:
            out[stack.pop()] = m.start()
    for opening in stack:
        out[opening] = len(masked)
    return out


def declarations(path: str, masked: str, closers: dict[int, int]) -> list[Decl]:
    if "func" not in masked and "var" not in masked and "subscript" not in masked:
        return []
    decls = []
    for m in DECL.finditer(masked):
        name = m.group("func") or m.group("var") or "subscript"
        kind = "func" if m.group("func") else ("var" if m.group("var") else "subscript")
        # The body's `{`: the first at bracket depth 0 after the signature; none (a protocol requirement, a
        # stored property) when a `}`, a `=` (a var's) or the next declaration comes first.
        open_, k = -1, m.end()
        while True:
            stop = SIGNATURE_STOP.search(masked, k)
            if stop is None:
                break
            c = stop.group()
            if c in "([":
                k = closers.get(stop.start(), len(masked)) + 1
                continue
            if c == "{":
                open_ = stop.start()
            elif c == "=" and kind != "var":
                k = stop.end()
                continue
            break
        if open_ < 0:
            continue
        end = closers.get(open_, len(masked))
        params = _params(masked[m.end():open_]) if kind != "var" else []
        decls.append(Decl(path, name, kind, m.start(), open_, end, params))
    return decls


def _line_of(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def allowed(lines: list[str], index: int) -> bool:
    if ALLOW.search(lines[index]):
        return True
    j = index - 1
    while j >= 0 and COMMENT_ONLY.match(lines[j]):
        if ALLOW.search(lines[j]):
            return True
        j -= 1
    return False


class Source(NamedTuple):
    path: str
    text: str
    masked: str
    lines: list
    decls: list
    closers: dict


def _collect_swift_paths(root: str) -> list[tuple[str, str]]:
    sources_dir = os.path.join(root, PACKAGE, "Sources")
    if not os.path.isdir(sources_dir):
        return []
    sep = os.sep
    root_prefix = root.rstrip(sep) + sep
    prefix_len = len(root_prefix)
    items: list[tuple[str, str]] = []
    stack = [sources_dir]
    while stack:
        dirpath = stack.pop()
        try:
            with os.scandir(dirpath) as it:
                entries = list(it)
        except OSError:
            continue
        for entry in entries:
            try:
                is_dir = entry.is_dir(follow_symlinks=True)
            except OSError:
                continue
            if is_dir:
                try:
                    is_link = entry.is_symlink()
                except OSError:
                    continue
                if not is_link:
                    stack.append(entry.path)
                continue
            if not entry.name.endswith(".swift"):
                continue
            path = entry.path
            if path.startswith(root_prefix):
                relative = path[prefix_len:] if sep == "/" else path[prefix_len:].replace(sep, "/")
            else:
                relative = os.path.relpath(path, root).replace(sep, "/")
            items.append((relative, path))
    items.sort(key=lambda pair: pair[0])
    return items


def _parse_source(relative: str, path: str) -> Source:
    with open(path, encoding="utf-8", errors="replace") as handle:
        text = handle.read()
    masked = mask_code(text)
    closers = brace_map(masked)
    return Source(relative, text, masked, text.split("\n"), declarations(relative, masked, closers), closers)


def _load_chunk_with_tokens(
    items: list[tuple[str, str]],
) -> list[tuple[Source, tuple[list[int], list[str]], tuple[list[int], list[int]]]]:
    out: list[tuple[Source, tuple[list[int], list[str]], tuple[list[int], list[int]]]] = []
    for relative, path in items:
        s = _parse_source(relative, path)
        out.append((s, tokens(s), _seed_spans(s)))
    return out


def load(root: str) -> list[Source]:
    return [_parse_source(relative, path) for relative, path in _collect_swift_paths(root)]


def _innermost(decls: list[Decl], offset: int) -> Decl | None:
    best = None
    for d in decls:
        if d.open < offset < d.end and (best is None or d.open > best.open):
            best = d
    return best


# A call (`name(`, `name {` a trailing closure) or a subscripted read (`name[`, a computed dictionary such as
# `chiefFaces[chief]`). A bare member read (`.isChief`) is not followed: most are stored properties.
TOKEN = re.compile(r"(?<![\w])\.?(?P<c>[A-Za-z_]\w*)(?=\(|\[|\s+\{)")


# An enum case pattern (`case .recipient(let item):`, `if case .done(let x) = y`, `case .a(let v), .b(let v):`) names
# a case, not a call: a `.name(` after `case` on its line, before the pattern's `:` or `=`, is not a token.
# (2026-12-14: `case .recipient(let item)` in HomeRecipientSuggestionsView's cell read as a call of a `recipient`
# function that reaches a Rust rule.)
CASE_PATTERN = re.compile(r"\bcase\b[^:=\n]*$")


def tokens(s: Source) -> tuple[list[int], list[str]]:
    """Offsets and names of every call (`name(`, `name[`, `name {`) and member read (`.name`) in S, in order;
    not an enum case in a `case` pattern."""
    masked = s.masked
    offsets: list[int] = []
    names: list[str] = []
    if "case" not in masked:
        for m in TOKEN.finditer(masked):
            offsets.append(m.start())
            names.append(m.group(1))
        return offsets, names
    for m in TOKEN.finditer(masked):
        start = m.start()
        if masked[start] == ".":
            line_start = masked.rfind("\n", 0, start) + 1
            if masked.find("case", line_start, start) != -1 and CASE_PATTERN.search(masked, line_start, start):
                continue
        offsets.append(start)
        names.append(m.group(1))
    return offsets, names


def _slice(tok: tuple[list[int], list[str]], start: int, end: int):
    offsets, names = tok
    i = bisect.bisect_left(offsets, start)
    while i < len(offsets) and offsets[i] < end:
        yield offsets[i], names[i]
        i += 1


def _unqualified(masked: str, offset: int) -> bool:
    k = offset - 1
    while k >= 0 and masked[k] in " \t":
        k -= 1
    return k < 0 or masked[k] != "."


def param_spans(s: Source) -> dict[str, list[tuple[int, int]]]:
    """{local parameter name: [(open, end) of the body of each declaration in S that takes a parameter so named]}."""
    spans: dict[str, list[tuple[int, int]]] = {}
    for d in s.decls:
        for _, local_name, _ in d.params:
            spans.setdefault(local_name, []).append((d.open, d.end))
    return spans


def param_call(s: Source, spans: dict[str, list[tuple[int, int]]], offset: int, name: str) -> bool:
    """Whether the call to NAME at OFFSET in S calls a parameter: unqualified, inside the body of a declaration (or
    of one it nests in) that takes a parameter of that local name. Swift resolves it to the closure the caller
    passed, never to a declaration elsewhere of that name: SidebarLayout.foldingDone's `limits` closure is not
    ChiefAvatarUploads.limits (a Rust call), which once made every sidebar layout a bridge caller."""
    return (name in spans and s.masked[offset] != "." and _unqualified(s.masked, offset)
            and any(a < offset < b for a, b in spans[name]))


def _local_clean(
    s: Source,
    toks: dict[str, tuple],
    via: dict[str, str],
    spans: dict[str, list[tuple[int, int]]] | None = None,
    seed_cache: dict[str, tuple[list[int], list[int]]] | None = None,
) -> set[str]:
    """Names S declares whose every declaration in S makes no bridge call and calls nothing in VIA: an unqualified
    call to one in S is that local declaration (a local pure `holdsConnect`, not CloudMachineRules')."""
    out: dict[str, bool] = {}
    if spans is None:
        spans = param_spans(s)
    for d in s.decls:
        clean = not _has_seed_in(s, d.open, d.end, seed_cache) and not any(
            n in via and n != d.name and not param_call(s, spans, o, n)
            for o, n in _slice(toks[s.path], d.open, d.end))
        out[d.name] = out.get(d.name, True) and clean
    return {n for n, clean in out.items() if clean}


def reach(
    sources: list[Source],
    toks: dict[str, tuple],
    *,
    seed_cache: dict[str, tuple[list[int], list[int]]] | None = None,
) -> dict[str, str]:
    """{name: the callee it reaches the bridge through} for every followed name that reaches a Rust bridge call.
    Two passes: the second drops the edges of unqualified calls to a file's own bridge-free declaration."""
    if seed_cache is None:
        seed_cache = {}
    counts: dict[str, int] = {}
    spans_map: dict[str, dict[str, list[tuple[int, int]]]] = {}
    for s in sources:
        spans_map[s.path] = param_spans(s)
        for d in s.decls:
            counts[d.name] = counts.get(d.name, 0) + 1
    via = _reach(sources, toks, {}, counts=counts, spans_map=spans_map, seed_cache=seed_cache)
    local = {s.path: _local_clean(s, toks, via, spans_map[s.path], seed_cache) for s in sources}
    return _reach(sources, toks, local, counts=counts, spans_map=spans_map, seed_cache=seed_cache) if any(local.values()) else via


def local_call(s: Source, offset: int, name: str, local: dict[str, set[str]]) -> bool:
    """Whether the call to NAME at OFFSET in S is S's own bridge-free declaration of it (see `_local_clean`)."""
    return name in local.get(s.path, ()) and _unqualified(s.masked, offset)


def _reach(
    sources: list[Source],
    toks: dict[str, tuple],
    local: dict[str, set[str]],
    *,
    counts: dict[str, int] | None = None,
    spans_map: dict[str, dict[str, list[tuple[int, int]]]] | None = None,
    seed_cache: dict[str, tuple[list[int], list[int]]] | None = None,
) -> dict[str, str]:
    if counts is None:
        counts = {}
        for s in sources:
            for d in s.decls:
                counts[d.name] = counts.get(d.name, 0) + 1
    followed = lambda n: n not in NOT_FOLLOWED and counts.get(n, 0) < AMBIGUOUS_AT
    via: dict[str, str] = {}
    callers: dict[str, set[str]] = {}
    has_local = bool(local)
    for s in sources:
        spans = spans_map[s.path] if spans_map is not None else param_spans(s)
        s_local = local.get(s.path) if has_local else None
        for d in s.decls:
            if not followed(d.name):
                continue
            for o, n in _slice(toks[s.path], d.open, d.end):
                if (s_local and n in s_local and _unqualified(s.masked, o)) or param_call(s, spans, o, n):
                    continue
                callers.setdefault(n, set()).add(d.name)
        seed_starts, _ = _seed_spans(s, seed_cache)
        for pos in seed_starts:
            d = _innermost(s.decls, pos)
            if d is not None and followed(d.name) and d.name not in via:
                via[d.name] = SEED_NAME
    queue = list(via)
    while queue:
        callee = queue.pop()
        for caller in sorted(callers.get(callee, ())):
            if caller not in via:
                via[caller] = callee
                queue.append(caller)
    return via


def chain(name: str, via: dict[str, str]) -> str:
    out, seen = [name], {name}
    while out[-1] in via and via[out[-1]] != SEED_NAME and via[out[-1]] not in seen:
        out.append(via[out[-1]])
        seen.add(out[-1])
    out.append(SEED_NAME)
    return " -> ".join(out)


_ROW_CLOSURE_NEEDLES = ("chiefAvatar", "rowSource", "row", "cell", "avatar")


def _row_regions(s: Source) -> list[tuple[int, int, str]]:
    regions = []
    masked = s.masked
    for d in s.decls:
        if d.kind == "func" and ROW_FUNC.match(d.name):
            regions.append((d.open, d.end, f"func {d.name}"))
    if "body" in masked and "some" in masked:
        decl_by_start = {d.start: d for d in s.decls}
        for m in BODY_VAR.finditer(masked):
            d = decl_by_start.get(m.start())
            if d is not None:
                regions.append((d.open, d.end, "var body"))
    if "ForEach" in masked:
        n = len(masked)
        for m in FOR_EACH.finditer(masked):
            close = s.closers.get(m.end() - 1, n)
            k = close + 1
            while k < n and masked[k] in " \t\n":
                k += 1
            end = s.closers.get(k, n) if k < n and masked[k] == "{" else close
            regions.append((m.start(), end, "ForEach"))
    if any(needle in masked for needle in _ROW_CLOSURE_NEEDLES):
        n = len(masked)
        for m in ROW_CLOSURE.finditer(masked):
            opening = m.end() - 1
            regions.append((opening, s.closers.get(opening, n), f"{m.group(1)}: closure"))
    return regions


def _action_spans(s: Source) -> list[tuple[int, int]]:
    """(open, close) of each event-handler closure in S (ACTION_CALL): its trailing or labeled `{ ... }`."""
    spans = []
    for m in ACTION_CALL.finditer(s.masked):
        k = m.end()
        while k < len(s.masked) and s.masked[k] in " \t\n":
            k += 1
        if k < len(s.masked) and s.masked[k] == "(":
            k = s.closers.get(k, len(s.masked)) + 1
            while k < len(s.masked) and s.masked[k] in " \t\n":
                k += 1
        if k < len(s.masked) and s.masked[k] == "{":
            spans.append((k, s.closers.get(k, len(s.masked))))
    return spans


def row_hits(
    sources: list[Source],
    via: dict[str, str],
    toks: dict[str, tuple],
    *,
    seed_cache: dict[str, tuple[list[int], list[int]]] | None = None,
) -> list[tuple[str, int, str, str]]:
    hits = []
    for s in sources:
        regions = _row_regions(s)
        if not regions:
            continue
        seen_lines: set[int] = set()
        actions = _action_spans(s)
        spans = param_spans(s)
        s_local = _local_clean(s, toks, via, spans, seed_cache)
        seed_starts, seed_ends = _seed_spans(s, seed_cache)
        for start, end, region in regions:
            found = []
            if seed_starts:
                si = bisect.bisect_left(seed_starts, start)
                while si < len(seed_starts) and seed_starts[si] < end:
                    if seed_ends[si] <= end:
                        found.append((seed_starts[si], SEED_NAME))
                    si += 1
            found += [(o, chain(n, via)) for o, n in _slice(toks[s.path], start, end)
                      if n in via and not (n in s_local and _unqualified(s.masked, o))
                      and not param_call(s, spans, o, n)]
            for offset, what in sorted(found):
                if any(a < offset < b for a, b in actions):
                    continue
                line = _line_of(s.masked, offset)
                if line in seen_lines or allowed(s.lines, line - 1):
                    continue
                seen_lines.add(line)
                hits.append((s.path, line, ROW_RULE, f"{region}: {what}: {s.lines[line - 1].strip()}"))
    return hits


def _bare(masked: str, local: str, start: int, end: int, labels: set[str] | None) -> list[int]:
    """Offsets in MASKED[START:END] where LOCAL is passed bare as an argument: `label: LOCAL` followed by `,` or
    `)` (any label when LABELS is None)."""
    rx = re.compile(rf"(?:\b(?P<l>\w+)\s*:\s*)?(?<![\w.]){re.escape(local)}\s*(?=[,)])")
    out = []
    for m in rx.finditer(masked, start, end):
        label = m.group("l")
        if labels is None and label is not None:
            out.append(m.start())
        elif labels is not None and (label in labels or (label is None and "_" in labels)):
            out.append(m.start())
    return out


def sinks(
    sources: list[Source],
    via: dict[str, str],
    *,
    seed_cache: dict[str, tuple[list[int], list[int]]] | None = None,
) -> dict[str, set[str]]:
    """{declaration name: argument labels} whose JSON parameter that declaration hands on bare, through any
    number of calls, as a field of a Rust bridge request."""
    out: dict[str, set[str]] = {}
    # Direct: a declaration that makes a bridge call and passes a JSONValue parameter bare into a labeled argument.
    sources = [s for s in sources if "JSONValue" in s.text]
    for s in sources:
        for d in s.decls:
            if not _has_seed_in(s, d.open, d.end, seed_cache) and not (d.name in via and via[d.name] == SEED_NAME):
                continue
            for label, local, typ in d.params:
                if "JSONValue" in typ and _bare(s.masked, local, d.open, d.end, None):
                    out.setdefault(d.name, set()).add(label)
    sink_res: dict[str, re.Pattern[str]] = {}
    changed = True
    while changed:
        changed = False
        for s in sources:
            for d in s.decls:
                for label, local, typ in d.params:
                    if "JSONValue" not in typ or label in out.get(d.name, set()):
                        continue
                    body = s.masked[d.open:d.end]
                    for sink, labels in list(out.items()):
                        if sink not in body:
                            continue
                        rx = sink_res.get(sink)
                        if rx is None:
                            rx = re.compile(rf"(?<![\w]){re.escape(sink)}\s*\(")
                            sink_res[sink] = rx
                        for call in rx.finditer(body):
                            opening = d.open + call.end() - 1
                            close = s.closers.get(opening, len(s.masked))
                            if _bare(s.masked, local, opening + 1, close, labels):
                                out.setdefault(d.name, set()).add(label)
                                changed = True
                                break
    return out


def file_hits(
    sources: list[Source],
    sink: dict[str, set[str]],
    *,
    seed_cache: dict[str, tuple[list[int], list[int]]] | None = None,
) -> list[tuple[str, int, str, str]]:
    hits = []
    sink_res = {name: re.compile(rf"(?<![\w]){re.escape(name)}\s*\(") for name in sink}
    for s in sources:
        if "fileRoot" not in s.text:
            continue
        for name, labels in sink.items():
            if name not in s.masked:
                continue
            for call in sink_res[name].finditer(s.masked):
                opening = call.end() - 1
                close = s.closers.get(opening, len(s.masked))
                for label, (a, b) in _work._arguments(s.masked, opening + 1, close).items():
                    if label in labels and FILE_ROOT.search(s.masked, a, b):
                        line = _line_of(s.masked, a)
                        if not allowed(s.lines, line - 1):
                            hits.append((s.path, line, FILE_RULE, f"{name}({label}:): {s.lines[line - 1].strip()}"))
                if "_" in labels:
                    first = s.masked[opening + 1:close].split(",", 1)[0]
                    if ":" not in first and FILE_ROOT.search(first):
                        line = _line_of(s.masked, opening)
                        if not allowed(s.lines, line - 1):
                            hits.append((s.path, line, FILE_RULE, f"{name}(_:): {s.lines[line - 1].strip()}"))
        seed_starts, seed_ends = _seed_spans(s, seed_cache)
        for start_pos, end_pos in zip(seed_starts, seed_ends):
            close = s.closers.get(end_pos - 1, len(s.masked))
            if FILE_ROOT.search(s.masked, end_pos, close):
                line = _line_of(s.masked, start_pos)
                if not allowed(s.lines, line - 1):
                    hits.append((s.path, line, FILE_RULE, f"{SEED_NAME}: {s.lines[line - 1].strip()}"))
    return hits


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _summarize_chunk(
    items: list[tuple[str, str]],
) -> list[tuple[str, str, list[tuple[str, bool, tuple[str, ...], tuple[str, ...]]], tuple[str, ...], bool, tuple[str, ...], bool, bool]]:
    """Extract compact call-graph and row/sink-relevance summaries per file without pickling full Source/tokens."""
    out = []
    bisect_left = bisect.bisect_left
    empty_tuple: tuple[str, ...] = ()
    for relative, path in items:
        with open(path, "rb") as handle:
            text = handle.read().decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        masked = mask_code(text)
        closers = brace_map(masked)
        decls = declarations(relative, masked, closers)
        s = Source(relative, text, masked, [], decls, closers)
        regions = _row_regions(s)
        if decls or regions:
            tok_offsets, tok_names = tokens(s)
            seed_starts, seed_ends = _seed_spans(s)
            spans = param_spans(s)
        else:
            tok_offsets, tok_names = [], []
            seed_starts, seed_ends = [], []
            spans = {}
        n_tok = len(tok_offsets)
        has_spans = bool(spans)

        decl_records: list[tuple[str, bool, tuple[str, ...], tuple[str, ...]]] = []
        has_bare_json = False
        text_has_json = "JSONValue" in text
        for d in decls:
            d_open = d.open
            d_end = d.end
            if text_has_json and not has_bare_json:
                for _lbl, loc, typ in d.params:
                    if "JSONValue" in typ and loc in masked[d_open:d_end]:
                        if re.search(rf"(?<![\w.]){re.escape(loc)}\s*[,)]", masked[d_open:d_end]):
                            has_bare_json = True
                            break
            has_seed = False
            if seed_starts:
                si = bisect_left(seed_starts, d_open)
                has_seed = si < len(seed_starts) and seed_ends[si] <= d_end
            qual: set[str] = set()
            unqual: set[str] = set()
            ti = bisect_left(tok_offsets, d_open)
            while ti < n_tok:
                o = tok_offsets[ti]
                if o >= d_end:
                    break
                n = tok_names[ti]
                ti += 1
                prev_ch = masked[o - 1] if o > 0 else ""
                if prev_ch not in ". \t":
                    is_unqual = True
                elif prev_ch == ".":
                    is_unqual = False
                else:
                    is_unqual = _unqualified(masked, o)
                if has_spans and is_unqual and n in spans and masked[o] != ".":
                    if any(a < o < b for a, b in spans[n]):
                        continue
                if is_unqual:
                    unqual.add(n)
                else:
                    qual.add(n)
            decl_records.append((
                d.name,
                has_seed,
                tuple(qual) if qual else empty_tuple,
                tuple(unqual) if unqual else empty_tuple,
            ))

        if seed_starts:
            seed_set: list[str] = []
            for pos in seed_starts:
                d = _innermost(decls, pos)
                if d is not None:
                    seed_set.append(d.name)
            seed_decl_names = tuple(dict.fromkeys(seed_set)) if seed_set else empty_tuple
        else:
            seed_decl_names = empty_tuple

        has_row_seed = False
        row_callees: set[str] = set()
        if regions:
            for start, end, _region in regions:
                if not has_row_seed and seed_starts:
                    si = bisect_left(seed_starts, start)
                    while si < len(seed_starts) and seed_starts[si] < end:
                        if seed_ends[si] <= end:
                            has_row_seed = True
                            break
                        si += 1
                ti = bisect_left(tok_offsets, start)
                while ti < n_tok:
                    o = tok_offsets[ti]
                    if o >= end:
                        break
                    n = tok_names[ti]
                    ti += 1
                    if has_spans and n in spans and masked[o] != "." and _unqualified(masked, o):
                        if any(a < o < b for a, b in spans[n]):
                            continue
                    row_callees.add(n)

        has_file_root = "fileRoot" in text
        out.append((
            relative,
            path,
            decl_records,
            seed_decl_names,
            has_row_seed,
            tuple(row_callees) if row_callees else empty_tuple,
            has_bare_json,
            has_file_root,
        ))
    return out


def _reach_from_summaries(
    summaries: list[tuple[str, str, list[tuple[str, bool, tuple[str, ...], tuple[str, ...]]], tuple[str, ...], bool, tuple[str, ...], bool, bool]],
) -> dict[str, str]:
    counts: dict[str, int] = {}
    for _rel, _path, decl_records, _sdn, _hrs, _rc, _hj, _hfr in summaries:
        for dname, _hs, _q, _u in decl_records:
            counts[dname] = counts.get(dname, 0) + 1

    def _run_pass(local_by_rel: dict[str, set[str]]) -> dict[str, str]:
        via: dict[str, str] = {}
        callers: dict[str, set[str]] = {}
        has_local = bool(local_by_rel)
        for rel, _path, decl_records, seed_decl_names, _hrs, _rc, _hj, _hfr in summaries:
            s_local = local_by_rel.get(rel) if has_local else None
            for dname, _hs, qual, unqual in decl_records:
                if dname in NOT_FOLLOWED or counts.get(dname, 0) >= AMBIGUOUS_AT:
                    continue
                for n in qual:
                    callers.setdefault(n, set()).add(dname)
                if s_local:
                    for n in unqual:
                        if n not in s_local:
                            callers.setdefault(n, set()).add(dname)
                else:
                    for n in unqual:
                        callers.setdefault(n, set()).add(dname)
            for dname in seed_decl_names:
                if dname not in NOT_FOLLOWED and counts.get(dname, 0) < AMBIGUOUS_AT and dname not in via:
                    via[dname] = SEED_NAME
        queue = list(via)
        while queue:
            callee = queue.pop()
            for caller in sorted(callers.get(callee, ())):
                if caller not in via:
                    via[caller] = callee
                    queue.append(caller)
        return via

    via = _run_pass({})
    local_by_rel: dict[str, set[str]] = {}
    any_local = False
    for rel, _path, decl_records, _sdn, _hrs, _rc, _hj, _hfr in summaries:
        out_clean: dict[str, bool] = {}
        for dname, has_seed, qual, unqual in decl_records:
            clean = not has_seed and not any(n in via and n != dname for n in qual) and not any(
                n in via and n != dname for n in unqual
            )
            out_clean[dname] = out_clean.get(dname, True) and clean
        cleaned = {n for n, is_clean in out_clean.items() if is_clean}
        if cleaned:
            any_local = True
            local_by_rel[rel] = cleaned
    return _run_pass(local_by_rel) if any_local else via


def collect(root: str) -> dict[str, dict[str, list[tuple[int, str]]]]:
    extend_seed(root)
    items = _collect_swift_paths(root)
    workers = min(_usable_cpus(), 8)
    use_summary_pool = (
        len(items) >= 256
        and workers >= 2
        and sys.platform != "win32"
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_summarize_chunk", None) is _summarize_chunk
    )
    if use_summary_pool:
        try:
            import multiprocessing

            chunk_size = max(64, (len(items) + workers * 4 - 1) // (workers * 4))
            chunks = [items[i:i + chunk_size] for i in range(0, len(items), chunk_size)]
            ctx = multiprocessing.get_context("fork")
            pool = ctx.Pool(processes=workers)
        except (OSError, ValueError):
            use_summary_pool = False
        else:
            try:
                batches = pool.map(_summarize_chunk, chunks)
                summaries = [entry for batch in batches for entry in batch]
                via = _reach_from_summaries(summaries)
                via_keys = via.keys()
                row_items: list[tuple[str, str]] = []
                sink_items: list[tuple[str, str]] = []
                file_items: list[tuple[str, str]] = []
                needed_paths: dict[str, str] = {}
                for rel, path, _dr, _sdn, has_row_seed, row_callees, has_json, has_file_root in summaries:
                    need_row = has_row_seed or any(n in via_keys for n in row_callees)
                    if need_row:
                        row_items.append((rel, path))
                        needed_paths[rel] = path
                    if has_json:
                        sink_items.append((rel, path))
                        needed_paths[rel] = path
                    if has_file_root:
                        file_items.append((rel, path))
                        needed_paths[rel] = path
                needed_list = sorted(needed_paths.items())
                parsed_by_rel: dict[str, Source] = {}
                toks: dict[str, tuple[list[int], list[str]]] = {}
                seed_cache: dict[str, tuple[list[int], list[int]]] = {}
                if len(needed_list) >= 32 and getattr(sys.modules.get(__name__), "_load_chunk_with_tokens", None) is _load_chunk_with_tokens:
                    n_chunk = max(16, (len(needed_list) + workers * 2 - 1) // (workers * 2))
                    n_chunks = [needed_list[i:i + n_chunk] for i in range(0, len(needed_list), n_chunk)]
                    for batch in pool.map(_load_chunk_with_tokens, n_chunks):
                        for s, t, seeds in batch:
                            parsed_by_rel[s.path] = s
                            toks[s.path] = t
                            seed_cache[s.path] = seeds
                else:
                    for rel, path in needed_list:
                        s = _parse_source(rel, path)
                        parsed_by_rel[rel] = s
                        toks[rel] = tokens(s)
                        seed_cache[rel] = _seed_spans(s)
                pool.close()
                pool.join()
            except BaseException:
                pool.terminate()
                pool.join()
                raise
            row_sources = [parsed_by_rel[rel] for rel, _ in row_items]
            sink_sources = [parsed_by_rel[rel] for rel, _ in sink_items]
            file_sources = [parsed_by_rel[rel] for rel, _ in file_items]
            result: dict[str, dict[str, list[tuple[int, str]]]] = {}
            for f, line, rule, text in (
                row_hits(row_sources, via, toks, seed_cache=seed_cache)
                + file_hits(file_sources, sinks(sink_sources, via, seed_cache=seed_cache), seed_cache=seed_cache)
            ):
                result.setdefault(f, {}).setdefault(rule, []).append((line, text))
            for rules in result.values():
                for hit_items in rules.values():
                    hit_items.sort()
            return result
    sources = load(root)
    toks = {s.path: tokens(s) for s in sources}
    seed_cache = {s.path: _seed_spans(s) for s in sources}
    via = reach(sources, toks, seed_cache=seed_cache)
    result = {}
    for f, line, rule, text in (
        row_hits(sources, via, toks, seed_cache=seed_cache)
        + file_hits(sources, sinks(sources, via, seed_cache=seed_cache), seed_cache=seed_cache)
    ):
        result.setdefault(f, {}).setdefault(rule, []).append((line, text))
    for rules in result.values():
        for hit_items in rules.values():
            hit_items.sort()
    return result


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=None)
    parser.add_argument("--update-baseline", action="store_true")
    parser.add_argument("--list", action="store_true", help="print every hit, not only the ratchet result")
    args = parser.parse_args()
    root = args.root or subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True,
                                       check=True).stdout.strip()
    hits = collect(root)
    counts = {f: {r: len(v) for r, v in rules.items()} for f, rules in sorted(hits.items())}
    baseline_path = os.path.join(root, BASELINE)
    if args.update_baseline:
        with open(baseline_path, "w", encoding="utf-8") as handle:
            json.dump(counts, handle, indent=1, sort_keys=True)
            handle.write("\n")
        total = sum(sum(r.values()) for r in counts.values())
        print(f"check-bridge-on-main: baseline written ({total} hits in {len(counts)} files)")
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
    failures = lowered = 0
    for f, rules in counts.items():
        for rule, count in rules.items():
            allowed_count = baseline.get(f, {}).get(rule, 0)
            if count > allowed_count:
                failures += 1
                print(f"bridge-on-main violation: {f}: {rule}: {count} hit(s), baseline {allowed_count}")
                for line, text in hits[f][rule]:
                    print(f"    {f}:{line}: {text}")
    for f, rules in baseline.items():
        for rule, allowed_count in rules.items():
            if counts.get(f, {}).get(rule, 0) < allowed_count:
                lowered += 1
                print(f"bridge-on-main: {f}: {rule}: {counts.get(f, {}).get(rule, 0)} hit(s), below baseline "
                      f"{allowed_count}: lower it with scripts/cmux-next/check-bridge-on-main.py --update-baseline")
    if failures:
        print(f"check-bridge-on-main: {failures} file/rule count(s) above the baseline. Cache the Rust answer in "
              "Swift (computed once per settings or rows change, read by the row), batch the rows into one call, "
              "or send only the keys the rule reads; `// bridge-ok: <reason>` for a reviewed exception.")
        return 1
    # A fix lowers a count without failing, so the fixes in flight (and this check) land in any order.
    total = sum(sum(r.values()) for r in counts.values())
    print(f"check-bridge-on-main: OK ({total} baselined hits in {len(counts)} files)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
