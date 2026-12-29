#!/usr/bin/env python3
"""FOCUS-ROUTE ratchet (plans/cmux-next/focus-loss-AUDIT.md, "Focus route").

The person typed in cmux and lost the keys with no key or click (Lawrence 2026-11-15: "cmux window
stays in focus, but the text input area is out of focus"). Every move of the keyboard goes through
one route that names its caller and its reason and can refuse a move the person did not start:

  - Swift: `FocusRoute(origin, reason).moveKeyboard(in:to:)`, `.makeKey(_:front:)`,
    `.activateApp()` (Packages/macOS/CmuxNext/Sources/CmuxNextDesign/FocusRoute/FocusRoute.swift);
  - web: `focusRoute(element, origin, reason)` and `blurRoute(element, reason)`
    (webviews/src/ui/focusRoute.ts).

This guard fails on a new direct call in product code:

  - Swift under Packages/macOS/CmuxNext/Sources: `makeFirstResponder(`, `makeKey()`,
    `makeKeyAndOrderFront(`, `NSApp.activate(` / `NSApplication.shared.activate(`;
  - TypeScript under webviews/src: `.focus(` and `.blur(` calls, and an `autoFocus` JSX prop that is
    not `{false}`.

A call that must stay direct (an override's `super` call, the route itself, a page-DOM script in a
Swift string) says why in a `focus-route: <reason>` comment on its line or the line above.
Declarations (`func makeFirstResponder`, overrides), `super.` calls and comment lines do not count.
Tests, playgrounds, galleries and fixtures are out of scope.

Files from before the route are listed in scripts/cmux-next/focus-routes-baseline.tsv with their
count. A file with more direct calls than its row (or calls and no row) fails. A file with fewer
prints a note to lower its row (`--update-baseline` lowers rows, never raises one), so the count
only goes down as call sites move to the route.

It runs through prepush-gate.py. An error in the guard prints a warning and passes (fail open).

Usage: scripts/cmux-next/check-focus-routes.py [repo-root] [--list] [--update-baseline]
"""

from __future__ import annotations

import os
import re
import sys
import threading

BASELINE = "scripts/cmux-next/focus-routes-baseline.tsv"
SWIFT_ROOT = "Packages/macOS/CmuxNext/Sources"
WEB_ROOT = "webviews/src"
ROUTE_FILES = {
    "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/FocusRoute/FocusRoute.swift",
    "webviews/src/ui/focusRoute.ts",
}
SKIP_DIRS = {"node_modules", ".build", "Playground", "Playgrounds", "gallery", "fixtures", "__tests__", "test", "tests"}
SKIP_FILE = re.compile(r"(Playground|Gallery|Fixture)[\w+]*\.swift$|\.(gallery|fixture|test|spec)\.tsx?$|Plays?\.ts$")

SWIFT_CALL = re.compile(
    r"(?<![\w.])(?:[\w.?!()\]]+\.)?makeFirstResponder\s*\("
    r"|\.makeKey\s*\(\s*\)|(?<![\w.])makeKey\s*\(\s*\)"
    r"|\bmakeKeyAndOrderFront\s*\("
    r"|\bNSApp(?:lication\.shared)?\.activate\s*\("
)
SWIFT_SKIP = re.compile(r"\bfunc\s+(?:makeFirstResponder|makeKey)|\boverride\s+func\b|\bsuper\.|^\s*(//|/\*|\*)")
WEB_CALL = re.compile(r"\.(?:focus|blur)\s*\(|\bautoFocus\b(?!\s*=\s*\{\s*false\s*\})(?=\s*(?:=|\s|/?>))")
WEB_SKIP = re.compile(r"^\s*(//|/\*|\*)|\bautoFocus\s*[?:]|\binterface\b")
MARKER = re.compile(r"focus-route:\s*\S")
# Every pattern needs one of these words: a file without them is skipped unscanned.
TRIGGERS = ("FirstResponder", "makeKey", "activate", "focus", "Focus", "blur")
_SWIFT_TRIGGERS = ("FirstResponder", "makeKey", "activate")
_WEB_TRIGGERS = ("focus", "Focus", "blur")
_SWIFT_TRIGGERS_B = tuple(w.encode("ascii") for w in _SWIFT_TRIGGERS)
_WEB_TRIGGERS_B = tuple(w.encode("ascii") for w in _WEB_TRIGGERS)
SWIFT_STRING = re.compile(r'"(?:[^"\\]|\\.)*"')
WEB_STRING = re.compile(r"`(?:[^`\\]|\\.)*`|'(?:[^'\\]|\\.)*'|\"(?:[^\"\\]|\\.)*\"")


def direct_calls(rel: str, text: str) -> list[tuple[int, str]]:
    """Each line of REL with a direct focus call that carries no `focus-route:` reason."""
    swift = rel.endswith(".swift")
    if swift:
        if "FirstResponder" not in text and "makeKey" not in text and "activate" not in text:
            return []
        call, skip, strings = SWIFT_CALL, SWIFT_SKIP, SWIFT_STRING
        lines = text.split("\n")
        out = []
        for index, line in enumerate(lines):
            if "FirstResponder" not in line and "makeKey" not in line and "activate" not in line:
                continue
            code = strings.sub('""', line) if '"' in line else line
            if not call.search(code) or skip.search(line):
                continue
            if MARKER.search(line) or (index > 0 and MARKER.search(lines[index - 1])):
                continue
            out.append((index + 1, line.strip()))
        return out
    if "focus" not in text and "Focus" not in text and "blur" not in text:
        return []
    call, skip, strings = WEB_CALL, WEB_SKIP, WEB_STRING
    lines = text.split("\n")
    out = []
    for index, line in enumerate(lines):
        if "focus" not in line and "Focus" not in line and "blur" not in line:
            continue
        code = strings.sub('""', line) if ('"' in line or "'" in line or "`" in line) else line
        if not call.search(code) or skip.search(line):
            continue
        if MARKER.search(line) or (index > 0 and MARKER.search(lines[index - 1])):
            continue
        out.append((index + 1, line.strip()))
    return out


def _scan_focus_chunk(items: list[tuple[str, str, bool]]) -> list[tuple[str, list[tuple[int, str]]]]:
    out: list[tuple[str, list[tuple[int, str]]]] = []
    for path, rel, is_swift in items:
        try:
            with open(path, "rb") as f:
                raw = f.read()
        except OSError:
            continue
        triggers_b = _SWIFT_TRIGGERS_B if is_swift else _WEB_TRIGGERS_B
        if not any(word in raw for word in triggers_b):
            continue
        text = raw.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        found = direct_calls(rel, text)
        if found:
            out.append((rel, found))
    return out


def scan(root: str) -> dict[str, list[tuple[int, str]]]:
    items: list[tuple[str, str, bool]] = []
    for top, suffixes, is_swift in ((SWIFT_ROOT, (".swift",), True), (WEB_ROOT, (".ts", ".tsx"), False)):
        base = os.path.join(root, top)
        if not os.path.isdir(base):
            continue
        top_clean = top.strip("/")
        init_prefix = "" if not top_clean or top_clean == "." else f"{top_clean}/"
        stack = [(base, init_prefix)]
        while stack:
            cur, rel_prefix = stack.pop()
            subdirs = []
            matched = []
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name not in SKIP_DIRS and not name.lower().endswith("playground"):
                                    subdirs.append((name, entry.path, f"{rel_prefix}{name}/"))
                                continue
                        except OSError:
                            continue
                        if not name.endswith(suffixes) or name.endswith(".d.ts") or SKIP_FILE.search(name):
                            continue
                        rel = f"{rel_prefix}{name}"
                        if rel in ROUTE_FILES:
                            continue
                        matched.append((name, entry.path, rel))
            except OSError:
                continue
            if matched:
                matched.sort(key=lambda item: item[0])
                for _, path, rel in matched:
                    items.append((path, rel, is_swift))
            if subdirs:
                subdirs.sort(key=lambda item: item[0], reverse=True)
                for _, dpath, dprefix in subdirs:
                    stack.append((dpath, dprefix))
    workers = min(os.cpu_count() or 1, 16)
    if (len(items) >= 128 and workers >= 2 and sys.platform != "win32"
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_focus_chunk", None) is _scan_focus_chunk):
        import multiprocessing
        chunk_size = max(64, (len(items) + workers * 4 - 1) // (workers * 4))
        chunks = [items[i:i + chunk_size] for i in range(0, len(items), chunk_size)]
        try:
            ctx = multiprocessing.get_context("fork")
            with ctx.Pool(processes=workers) as pool:
                rows = [row for group in pool.map(_scan_focus_chunk, chunks) for row in group]
        except (OSError, ValueError):
            rows = _scan_focus_chunk(items)
    else:
        rows = _scan_focus_chunk(items)
    return dict(rows)


def read_baseline(root: str) -> dict[str, int]:
    rows: dict[str, int] = {}
    path = os.path.join(root, BASELINE)
    if not os.path.exists(path):
        return rows
    with open(path, encoding="utf-8") as f:
        for raw in f:
            line = raw.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 2 or not parts[1].isdigit():
                print(f"check-focus-routes: bad baseline row: {line!r}", file=sys.stderr)
                sys.exit(2)
            rows[parts[0]] = int(parts[1])
    return rows


HEADER = (
    "# Direct keyboard focus calls per file from before the focus route (check-focus-routes.py).\n"
    "# Only lowered: move a call to FocusRoute (Swift) or focusRoute (web), then --update-baseline.\n"
)


def write_baseline(root: str, rows: dict[str, int]) -> None:
    with open(os.path.join(root, BASELINE), "w", encoding="utf-8") as f:
        f.write(HEADER)
        for rel in sorted(rows):
            if rows[rel] > 0:
                f.write(f"{rel}\t{rows[rel]}\n")


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    root = os.path.abspath(args[0]) if args else os.getcwd()
    hits = scan(root)
    if "--list" in argv:
        for rel, found in sorted(hits.items()):
            for number, line in found:
                print(f"{rel}:{number}: {line}")
        return 0
    baseline = read_baseline(root)
    if "--update-baseline" in argv:
        fresh = not os.path.exists(os.path.join(root, BASELINE))
        rows = {rel: len(found) for rel, found in hits.items()} if fresh else {
            rel: min(allowed, len(hits.get(rel, []))) for rel, allowed in baseline.items()}
        write_baseline(root, rows)
        print(f"check-focus-routes: wrote {BASELINE} ({sum(rows.values())} line(s) in {len([r for r in rows.values() if r])} file(s))")
        return 0
    status = 0
    for rel, found in sorted(hits.items()):
        allowed = baseline.get(rel, 0)
        if len(found) > allowed:
            status = 1
            print(
                f"check-focus-routes: {rel} has {len(found)} direct focus call(s), baseline {allowed}. Move the keyboard "
                "through the focus route, which names the caller and the reason and refuses a move the person did not "
                "start: Swift `FocusRoute(.person or .system, \"why\").moveKeyboard(in:to:)` / `.makeKey(_:)` / "
                "`.activateApp()`, web `focusRoute(element, \"person\" or \"system\", \"why\")`. A call that must stay "
                "direct says why in a `focus-route: <reason>` comment.",
                file=sys.stderr,
            )
            for number, line in found:
                print(f"  {rel}:{number}: {line}", file=sys.stderr)
    for rel, allowed in sorted(baseline.items()):
        count = len(hits.get(rel, []))
        if count < allowed:
            print(f"check-focus-routes: {rel} now has {count} direct focus call(s), baseline {allowed}: "
                  f"lower its row ({sys.argv[0]} --update-baseline).", file=sys.stderr)
    if status == 0:
        print(f"check-focus-routes: ok ({sum(len(v) for v in hits.values())} baselined call(s) in {len(hits)} file(s))")
    return status


def guarded_main(argv: list[str]) -> int:
    """`main`, failing open on a bug in the guard (not on a finding)."""
    try:
        return main(argv)
    except SystemExit:
        raise
    except Exception as error:  # noqa: BLE001 - fail open on any guard bug
        print(f"check-focus-routes: WARNING: the guard failed ({type(error).__name__}: {error}); not applied.",
              file=sys.stderr)
        return 0


if __name__ == "__main__":
    sys.exit(guarded_main(sys.argv[1:]))
