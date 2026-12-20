#!/usr/bin/env python3
# Reads (scripts/ci/guard_step_inputs.py; check_pool_affected.py --verify --match check-flag-default-drift.py holds it):
# guard-inputs: Packages/**/*.swift cmux-tui/**/*.rs cmux-next-ios/**/*.rs cmux-next-ios/**/*.swift plans/**/*.json docs/**/*.md plans/**/*.md
"""Fails when an environment switch read against a literal disagrees with the default its own comments state.

A switch read as `== "1"` is off when unset; one read as `!= "0"` is on when unset. memory-per-chat, 2026-11-28:
CMUX_NEXT_CHAT_RENDERER_RECYCLE was read `== "1"` while its doc comment and #61534 said "on by default", so the
feature was off in every build and the bench recorded 1.357x per chat with it off (fixed in cmux#64383). The default
lived in two places and drifted. This reads every such comparison (directly on the name, or through a constant that
holds it) and the comments around the read and the constant, and names each one whose comment claims the other
default. It also reads what the docs, plans and arch exceptions say about each switch by name ("on unless NAME=0",
"NAME=0 turns it off", "off unless NAME=1", ...): #61534's arch exception said on while the code read `== "1"`. The
memory-agents bench prints the gates it depends on and refuses rows with one off
(memory-agents-cron.py GATES), so a measurement cannot hide the same drift.

Usage: check-flag-default-drift.py [ROOT]   (exit 1 and one line per mismatch)
"""
from __future__ import annotations

import multiprocessing
import os
import re
import subprocess
import sys
import threading

EXTS = (".swift", ".rs")
NAME = r"[A-Z][A-Z0-9_]{5,}"
IDENT = r"[A-Za-z_][A-Za-z0-9_.:]*"
CONST = re.compile(r'(?:static let|let|const|pub const|pub\(crate\) const|static)\s+([A-Za-z_][A-Za-z0-9_]*)\s*'
                   r'(?::\s*&?(?:\'static\s+)?\w*\s*)?=\s*"(' + NAME + r')"')
# The key is a literal name in quotes or an identifier; the comparison is to an on-literal (default off) or not-equal
# to an off-literal (default on).
KEY = r'(?:"(?P<lit>' + NAME + r')"|(?P<id>' + IDENT + r'))'
READS = [
    ("off", re.compile(r'\[\s*' + KEY + r'\s*\]\s*==\s*"(?:1|true|yes)"')),
    ("off", re.compile(r'var(?:_os)?\(\s*' + KEY + r'\s*\)[^;\n]{0,50}?==\s*(?:Ok\(|Some\()?"(?:1|true)"')),
    ("on", re.compile(r'\[\s*' + KEY + r'\s*\]\s*!=\s*"(?:0|false|no)"')),
    ("on", re.compile(r'var(?:_os)?\(\s*' + KEY + r'\s*\)[^;\n]{0,50}?!=\s*(?:Ok\(|Some\()?"(?:0|false)"')),
]
CLAIM = {
    "on": re.compile(r"on by default|defaults? (?:to )?on\b|enabled by default|=0 turns (?:it |\w+ )?off|"
                     r"anything else, or unset, leaves it on", re.I),
    "off": re.compile(r"off by default|defaults? (?:to )?off\b|disabled by default|default-off|"
                      r"=1 turns (?:it |\w+ )?on", re.I),
}
COMMENT = re.compile(r"^\s*(?://|#|\*|/\*)")
NAME_RE = re.compile(NAME)
IDENT_SPLIT = re.compile(r"[.:]")


def _active_reads(text: str) -> list[tuple[str, re.Pattern[str]]]:
    """Return the READS entries that can possibly match in `text` (lossless whole-text pre-filter)."""
    has_eq = "==" in text
    has_ne = "!=" in text
    if not has_eq and not has_ne:
        return []
    has_bracket = "]" in text
    has_var = "var" in text
    active: list[tuple[str, re.Pattern[str]]] = []
    if has_eq:
        if has_bracket and ('"1"' in text or '"true"' in text or '"yes"' in text) and READS[0][1].search(text):
            active.append(READS[0])
        if has_var and ('"1"' in text or '"true"' in text) and READS[1][1].search(text):
            active.append(READS[1])
    if has_ne:
        if has_bracket and ('"0"' in text or '"false"' in text or '"no"' in text) and READS[2][1].search(text):
            active.append(READS[2])
        if has_var and ('"0"' in text or '"false"' in text) and READS[3][1].search(text):
            active.append(READS[3])
    return active


def comments(lines: list[str], index: int, before: int = 6) -> str:
    """The comment lines right above line `index` (0-based) and any trailing comment on it."""
    out = []
    i = index - 1
    while i >= 0 and index - i <= before and COMMENT.match(lines[i]):
        out.append(lines[i])
        i -= 1
    tail = lines[index].split("//", 1)
    return " ".join(out + ([tail[1]] if len(tail) == 2 else []))


def named_claims(text: str, names: set[str]) -> list[tuple[str, str, int]]:
    """(name, on|off, 0-based line) for each line that states a switch's default by its name (pure)."""
    if not names or ("=0" not in text and "=1" not in text):
        return []
    out = []
    for i, line in enumerate(text.split("\n")):
        if "=0" not in line and "=1" not in line:
            continue
        for name in set(NAME_RE.findall(line)) & names:
            n = re.escape(name)
            if re.search(rf"(?:on|enabled|runs) unless `?{n}=0|{n}=0`? (?:turns|switches|keeps) (?:it |\w+ )?off", line, re.I):
                out.append((name, "on", i))
            if re.search(rf"(?:off|disabled) unless `?{n}=1|{n}=1`? (?:turns|switches) (?:it |\w+ )?on|opt in with `?{n}=1",
                         line, re.I):
                out.append((name, "off", i))
    return out


def _scan_code(path: str, text: str) -> tuple[list[str], dict[str, set[str]]]:
    """Single-pass extraction of mismatches and code defaults for one file."""
    active = _active_reads(text)
    if not active:
        return [], {}
    lines = text.split("\n")
    consts: dict[str, tuple[str, int]] = {}
    if '"' in text and ("let " in text or "const " in text or "static " in text):
        for i, line in enumerate(lines):
            if '"' in line:
                for m in CONST.finditer(line):
                    consts[m.group(1)] = (m.group(2), i)
    found: list[str] = []
    defaults: dict[str, set[str]] = {}
    for i, line in enumerate(lines):
        if "==" not in line and "!=" not in line:
            continue
        for default, pattern in active:
            for m in pattern.finditer(line):
                name, where = m.group("lit"), [i]
                if not name:
                    ident = IDENT_SPLIT.split(m.group("id") or "")[-1]
                    if ident not in consts:
                        continue
                    name, at = consts[ident]
                    where.append(at)
                defaults.setdefault(name, set()).add(default)
                other = "on" if default == "off" else "off"
                said = " ".join(comments(lines, w) for w in where)
                # A comment that names the switch with =0/=1 only counts when it names this switch.
                if CLAIM[other].search(said) and not CLAIM[default].search(said):
                    found.append(f"{path}:{i + 1}: {name} is {default} when unset in the code, but its comment says "
                                 f"{other} by default")
    return found, defaults


def defaults_in(text: str) -> dict[str, set[str]]:
    """Each switch's default as the code reads it in one file (pure): name -> {"on", "off"}."""
    return _scan_code("", text)[1]


def check_named(defaults: dict[str, set[str]], docs: dict[str, str]) -> list[str]:
    """Docs that state a switch's default by name against the code's one default for it (pure). A switch the code
    reads both ways is left to check_text (two readers of one name)."""
    found = []
    single = {name: next(iter(d)) for name, d in defaults.items() if len(d) == 1}
    if not single:
        return found
    single_names = set(single)
    for path, text in sorted(docs.items()):
        for name, said, i in named_claims(text, single_names):
            if said != single[name]:
                found.append(f"{path}:{i + 1}: says {name} is {said} by default, but the code reads it {single[name]} "
                             f"when unset")
    return found


def check_text(path: str, text: str) -> list[str]:
    """Mismatches in one file (pure)."""
    return _scan_code(path, text)[0]


_DRIFT_ROOT = ""


def _scan_drift_chunk(
    chunk: list[str],
) -> tuple[list[str], dict[str, set[str]], list[tuple[str, list[tuple[int, str]]]]]:
    root = _DRIFT_ROOT
    found: list[str] = []
    defaults: dict[str, set[str]] = {}
    eq_docs: list[tuple[str, list[tuple[int, str]]]] = []
    for rel in chunk:
        try:
            with open(os.path.join(root, rel), "rb") as f:
                raw = f.read()
        except OSError:
            continue
        has_eq_flag = b"=0" in raw or b"=1" in raw
        has_code = (
            rel.endswith(EXTS)
            and (b"==" in raw or b"!=" in raw)
            and (b'"0"' in raw or b'"1"' in raw or b'"true"' in raw or b'"false"' in raw)
        )
        if not has_eq_flag and not has_code:
            continue
        text = raw.decode("utf-8", "ignore")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        if has_eq_flag:
            eq_lines = [(i, line) for i, line in enumerate(text.split("\n")) if "=0" in line or "=1" in line]
            if eq_lines:
                eq_docs.append((rel, eq_lines))
        if has_code:
            file_found, file_defaults = _scan_code(rel, text)
            if file_found:
                found.extend(file_found)
            for name, d in file_defaults.items():
                defaults.setdefault(name, set()).update(d)
    return found, defaults, eq_docs


def _check_named_lines(
    defaults: dict[str, set[str]],
    eq_docs: list[tuple[str, list[tuple[int, str]]]],
) -> list[str]:
    single = {name: next(iter(d)) for name, d in defaults.items() if len(d) == 1}
    if not single:
        return []
    single_names = set(single)
    on_res: dict[str, re.Pattern[str]] = {}
    off_res: dict[str, re.Pattern[str]] = {}
    found: list[str] = []
    for path, eq_lines in eq_docs:
        for i, line in eq_lines:
            matched_names = set(NAME_RE.findall(line)) & single_names
            if not matched_names:
                continue
            for name in sorted(matched_names):
                on_re = on_res.get(name)
                if on_re is None:
                    n = re.escape(name)
                    on_re = on_res[name] = re.compile(
                        rf"(?:on|enabled|runs) unless `?{n}=0|{n}=0`? (?:turns|switches|keeps) (?:it |\w+ )?off",
                        re.I,
                    )
                    off_res[name] = re.compile(
                        rf"(?:off|disabled) unless `?{n}=1|{n}=1`? (?:turns|switches) (?:it |\w+ )?on|opt in with `?{n}=1",
                        re.I,
                    )
                if on_re.search(line) and "on" != single[name]:
                    found.append(f"{path}:{i + 1}: says {name} is on by default, but the code reads it {single[name]} "
                                 f"when unset")
                if off_res[name].search(line) and "off" != single[name]:
                    found.append(f"{path}:{i + 1}: says {name} is off by default, but the code reads it {single[name]} "
                                 f"when unset")
    return found


def main(argv: list[str]) -> int:
    global _DRIFT_ROOT
    root = argv[1] if len(argv) > 1 else os.getcwd()
    listed = subprocess.run(
        [
            "git", "-c", "core.quotePath=false", "-C", root, "ls-files", "-z",
            "--", "plans/*.json", "*.md", *[f"*{e}" for e in EXTS],
        ],
        capture_output=True, check=True, timeout=60,
    )
    tracked = sorted({p for p in listed.stdout.decode("utf-8", "surrogateescape").split("\0") if p})
    found: list[str] = []
    defaults: dict[str, set[str]] = {}
    eq_docs: list[tuple[str, list[tuple[int, str]]]] = []

    workers = min(os.cpu_count() or 1, 8)
    _DRIFT_ROOT = root
    try:
        if (
            len(tracked) >= 256
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_drift_chunk", None) is _scan_drift_chunk
        ):
            chunk_size = max(64, (len(tracked) + workers * 4 - 1) // (workers * 4))
            chunks = [tracked[i:i + chunk_size] for i in range(0, len(tracked), chunk_size)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_drift_chunk, chunks)
            except (OSError, ValueError):
                parts = [_scan_drift_chunk(tracked)]
        else:
            parts = [_scan_drift_chunk(tracked)]
    finally:
        _DRIFT_ROOT = ""

    for p_found, p_defaults, p_docs in parts:
        found.extend(p_found)
        for name, d in p_defaults.items():
            defaults.setdefault(name, set()).update(d)
        eq_docs.extend(p_docs)
    found += _check_named_lines(defaults, eq_docs)
    for line in found:
        print(line)
    if found:
        print(f"check-flag-default-drift: {len(found)} switch(es) whose code default and written default disagree; "
              "fix the one that is wrong (a default Leo set stays; a stale comment changes)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
