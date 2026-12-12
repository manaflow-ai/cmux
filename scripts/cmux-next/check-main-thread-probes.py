#!/usr/bin/env python3
"""No `Thread.isMainThread` or `Thread.current` inside an async function or async closure (Sources and Tests).

Why: Foundation marks both `noasync`, so in an async context they do not compile ("unavailable from async
contexts"), whatever the function's actor: #79947 added `#expect(Thread.isMainThread)` to an `async` test of a
`@MainActor` suite (SettingsBillingUsageTests.swift:70), no pull-request check compiled the test target, and
feat-cmux-next's Swift tests went red until #80012. This lint reads the source, so it catches that in seconds
on every pull request, with no build.

What to write instead, by RFD 0226 (docs/rfd/0226-chrome-threading-model.md: the main thread renders cached
state only): main-thread-ness is the main actor's isolation, not a thread probe. In async code say it with
isolation (`@MainActor` on the function or `await MainActor.run { }`) or check it with
`MainActor.assertIsolated()` / `MainActor.preconditionIsolated()`; a test that must see the thread itself reads
`pthread_main_np() != 0`. A sync helper may still read `Thread.isMainThread`.

A hit is allowed only with `// main-thread-probe-allow: <reason>` on its line or the line above (none today).

Usage: check-main-thread-probes.py [--root DIR] [FILE...]   (no FILE: every .swift file under ROOT/Packages)
Exit 0 clean, 1 with findings (one `path:line: ...` line each).
"""
from __future__ import annotations

import argparse
import importlib.util
import os
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("swift_source_mask", HERE.parent / "swift_source_mask.py")
_mask = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_mask)
mask_swift_source = _mask.mask_swift_source

PROBE = re.compile(r"\bThread\s*\.\s*(isMainThread|current)\b")
ALLOW = re.compile(r"//\s*main-thread-probe-allow:\s*\S")
RULE = ("Thread.{name} in an async context: Foundation marks it noasync, so this does not compile "
        "(#79947 -> #80012). RFD 0226: the main thread is the main actor's isolation; use "
        "MainActor.assertIsolated(), @MainActor or await MainActor.run, or pthread_main_np() != 0 in a test")

FUNC = re.compile(r"(?:^|[^\w.])(func\s+[^\s(<]+|init[?!]?|subscript)\s*(<[^{]*?>)?\s*\(")
ACCESSOR = re.compile(r"^\s*(get|set|willSet|didSet)\b")
TYPE = re.compile(r"(?:^|[^\w.])(struct|class|enum|extension|actor|protocol)\s+\w")
CONTROL = re.compile(r"^\s*(if|guard|for|while|do|catch|else|switch|defer|repeat|case|default)\b")
# Closures whose body is async by the API: an unstructured or child task, and the task-group bodies.
ASYNC_CLOSURE_HEAD = re.compile(
    r"(\bTask(\s*<[^{]*>)?(\s*\.\s*detached)?|\.\s*(addTask|addTaskUnlessCancelled|addDiscardingTask)"
    r"|\bwith(Throwing)?(Discarding)?TaskGroup|\bwithTaskCancellationHandler(\s*\(\s*operation\s*:)?)"
    r"\s*(\((?:[^()]|\([^()]*\))*\))?\s*$")
CLOSURE_SIGNATURE_ASYNC = re.compile(r"^\s*(\[[^\]]*\]\s*)?(\([^)]*\)|[\w\s,]*?)\s*async\b[^{}]*?\bin\b")


def _after_parameters(header: str, start: int) -> str:
    depth = 0
    for index in range(start, len(header)):
        depth += (header[index] == "(") - (header[index] == ")")
        if depth == 0:
            return header[index + 1:]
    return ""


def _async_effect(rest: str) -> bool:
    return bool(re.search(r"\basync\b", rest.split("->", 1)[0]))


def scopes(masked: str) -> list[tuple[int, int, bool]]:
    """(open, close, async) for every brace in MASKED, by what opens it: a function or accessor is async when its
    effects say so, a type resets to sync, control flow inherits, a closure is async for Task / task-group bodies
    or an `async ... in` signature, and sync otherwise."""
    out: list[tuple[int, int, bool]] = []
    stack: list[tuple[int, bool]] = []
    boundary = 0
    for index, char in enumerate(masked):
        if char == "{":
            header = masked[boundary:index]
            parent = stack[-1][1] if stack else False
            lines = [line for line in header.split("\n") if line.strip()]
            last = lines[-1] if lines else ""
            func = None
            for func in FUNC.finditer(header):
                pass
            if func:
                is_async = _async_effect(_after_parameters(header, func.end() - 1))
            elif TYPE.search(header):
                is_async = False
            elif ACCESSOR.match(last):
                is_async = _async_effect(last)
            elif CONTROL.match(last) or re.match(r"^\s*\}?\s*(else|catch)\b", last):
                is_async = parent
            elif ASYNC_CLOSURE_HEAD.search(last) or CLOSURE_SIGNATURE_ASYNC.match(masked[index + 1:index + 400]):
                is_async = True
            else:
                is_async = False  # a computed property, or a closure whose signature does not say async
            stack.append((index, is_async))
            boundary = index + 1
        elif char == "}":
            if stack:
                start, is_async = stack.pop()
                out.append((start, index, is_async))
            boundary = index + 1
        elif char == ";":
            boundary = index + 1
    return out


def findings(text: str) -> list[tuple[int, str]]:
    if "Thread" not in text:
        return []
    masked = mask_swift_source(text)
    if not PROBE.search(masked):
        return []
    lines = text.split("\n")
    spans = scopes(masked)
    out = []
    for match in PROBE.finditer(masked):
        inner = None
        for start, end, is_async in spans:
            if start < match.start() < end and (inner is None or start > inner[0]):
                inner = (start, is_async)
        if inner is None or not inner[1]:
            continue
        line = masked.count("\n", 0, match.start())
        if ALLOW.search(lines[line]) or (line > 0 and ALLOW.search(lines[line - 1])):
            continue
        out.append((line + 1, RULE.format(name=match.group(1))))
    return out


def swift_files(root: Path) -> list[Path]:
    found = []
    for base, dirs, files in os.walk(root / "Packages"):
        dirs[:] = [d for d in dirs if d not in (".build", "node_modules") and not d.startswith(".")]
        found.extend(Path(base) / name for name in files if name.endswith(".swift"))
    return sorted(found)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--root", default=str(HERE.parents[1]))
    parser.add_argument("files", nargs="*")
    args = parser.parse_args(argv)
    root = Path(args.root).resolve()
    paths = [Path(name) for name in args.files] or swift_files(root)
    count = 0
    for path in paths:
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError as error:
            print(f"main-thread probes: {path}: unreadable ({error})", file=sys.stderr)
            return 2
        for line, message in findings(text):
            shown = os.path.relpath(path, root) if path.is_absolute() or args.files == [] else str(path)
            print(f"main-thread probes: {shown}:{line}: {message}")
            count += 1
    if count:
        print(f"main-thread probes: {count} finding(s); see RFD 0226 (docs/rfd/0226-chrome-threading-model.md)")
        return 1
    print(f"main-thread probes: clean ({len(paths)} Swift files)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
