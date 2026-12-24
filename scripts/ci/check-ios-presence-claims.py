#!/usr/bin/env python3
"""Fail when iPhone app copy claims a Mac is asleep.

Usage: check-ios-presence-claims.py [ROOT ...]
       (default: cmux-next-ios/ Packages/iOS/ and the phone's Rust crates under cmux-tui/crates/)

The phone can't know a Mac sleeps. The cmux service only knows that no Mac has cmux
connected, which also happens when cmux quit, is restarting or the Mac has no network.
Aziz, 2026-11-25: "it says mac is asleep incorrect" (cmux#57792). So phone copy says
"offline" instead. A hedged line ("The Mac may be asleep") is fine; so is another
subject ("display is asleep", Chief's "Computer is asleep", whose state is real).

The whole tree is scanned, not just added lines: the regression was a string that
was already there. Every screen's copy is in scope: Swift sources, the string catalogs
(.xcstrings, .strings) a screen reads its words from, and the Rust crates that now
decide Mac reachability for the phone (cmux#58534). Aziz, 2026-11-26, about several
screens: "despite my mac being connected". A line that truly knows (a state the service reports) can carry
`presence-ok: <why>` on it or on one of the two lines above it.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOTS = (
    "cmux-next-ios/",
    "Packages/iOS/",
    "cmux-tui/crates/cmux-mobile-core/",
    "cmux-tui/crates/cmux-mobile-host-core/",
    "cmux-tui/crates/cmux-mobile-ffi/",
)
SUFFIXES = (".swift", ".xcstrings", ".strings", ".rs")
SKIP_PARTS = (
    "/Tests/", "/UITests/", "Tests.swift", "/tests/", "_tests.rs", "/.build/", "/target/",
    "Mock", "Preview", "Gallery",
)
_PRUNE_DIRS = frozenset(("Tests", "UITests", "tests", ".build", "target"))

STRING = re.compile(r'"(?:[^"\\]|\\.)*"')
# "<Mac|Macs|\(name)> is/are asleep" (also 's / ’s). Other subjects pass.
CLAIM = re.compile(
    r"(?i)(?:\bmacs?|\\\([^()]*(?:\([^()]*\)[^()]*)*\))\s*(?:\b(?:is|are)\s+|['’]s\s+|['’]re\s+)asleep\b"
)
OK_MARK = re.compile(r"presence-ok\s*:\s*\S")
COMMENT = re.compile(r"^\s*(//|///|\*|/\*)")


def in_scope(path: str) -> bool:
    return path.endswith(SUFFIXES) and not any(p in path for p in SKIP_PARTS)


def findings_for(path: str, lines: list[str]) -> list[tuple[str, int, str]]:
    found = []
    for i, line in enumerate(lines):
        if "asleep" not in line.lower():
            continue
        if COMMENT.match(line):
            continue
        if not any(CLAIM.search(s) for s in STRING.findall(line)):
            continue
        if any(OK_MARK.search(lines[j]) for j in range(max(0, i - 2), i + 1)):
            continue
        found.append((path, i + 1, line.strip()[:110]))
    return found


def _rg_candidates(root_path: Path) -> list[Path] | None:
    if shutil.which("rg") is None or not root_path.is_dir():
        return None
    cmd = [
        "rg", "--no-config", "--no-ignore", "--hidden", "-a", "-l", "-F", "-i", "-0",
        "-g", "*.swift", "-g", "*.xcstrings", "-g", "*.strings", "-g", "*.rs",
        "-g", "!Tests/**", "-g", "!**/Tests/**",
        "-g", "!UITests/**", "-g", "!**/UITests/**",
        "-g", "!tests/**", "-g", "!**/tests/**",
        "-g", "!.build/**", "-g", "!**/.build/**",
        "-g", "!target/**", "-g", "!**/target/**",
        "-e", "asleep",
        "--", str(root_path),
    ]
    try:
        res = subprocess.run(cmd, capture_output=True, timeout=30, env=dict(os.environ, LC_ALL="C"))
    except (OSError, subprocess.TimeoutExpired):
        return None
    if res.returncode not in (0, 1):
        return None
    paths: list[Path] = []
    for raw_p in res.stdout.decode("utf-8", errors="surrogateescape").split("\0"):
        if not raw_p:
            continue
        p = Path(raw_p)
        if in_scope(p.as_posix()):
            paths.append(p)
    paths.sort()
    return paths


def _walk_candidates(root_path: Path) -> list[Path]:
    if not root_path.is_dir():
        return []
    paths: list[Path] = []
    stack = [str(root_path)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    if is_dir:
                        if name not in _PRUNE_DIRS and not entry.is_symlink():
                            stack.append(entry.path)
                    elif name.endswith(SUFFIXES):
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        p = Path(entry.path)
                        if in_scope(p.as_posix()):
                            paths.append(p)
        except OSError:
            continue
    paths.sort()
    return paths


def scan(roots: list[str]) -> list[tuple[str, int, str]]:
    found: list[tuple[str, int, str]] = []
    for root in roots:
        root_path = Path(root)
        if not root_path.exists():
            continue
        if root_path.is_file():
            candidates = [root_path] if in_scope(root_path.as_posix()) else []
        else:
            candidates = _rg_candidates(root_path)
            if candidates is None:
                candidates = _walk_candidates(root_path)
        for p in candidates:
            try:
                raw_b = p.read_bytes()
            except OSError:
                continue
            if b"asleep" not in raw_b.lower():
                continue
            rel = p.as_posix()
            text = raw_b.decode("utf-8", errors="replace")
            if "\r" in text:
                text = text.replace("\r\n", "\n").replace("\r", "\n")
            found += findings_for(rel, text.splitlines())
    return found


def main(argv: list[str]) -> int:
    found = scan(argv[1:] or list(ROOTS))
    for path, n, text in found:
        print(f"::error file={path},line={n}::phone copy claims a Mac is asleep: {text}")
        print(f"ASLEEP  {path}:{n}  {text}")
    if found:
        print(
            f"\nFAIL: {len(found)} line(s) in the iPhone app say a Mac is asleep.\n"
            "The service only knows no Mac has cmux connected: say \"offline\" (cmux#57792).\n"
            "A state the service truly reports: add `presence-ok: <why>` on the line or the two above it."
        )
        return 1
    print("OK: no iPhone copy claims a Mac is asleep.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
