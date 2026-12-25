#!/usr/bin/env python3
"""Dev build state paths ratchet (AGENTS.md "Dev builds are separate"; Swift `BuildStatePaths`).

The user, 2026-11-16: "for dev builds we must make sure that all such values and configurations have a dev build
isolation that prevents each dev build from deriving state from each other even from prod."

A path every build resolves the same way (`~/.config/cmux/...`, a fixed folder in Application Support or Caches, a
fixed UserDefaults suite or Keychain service, `~/.cmux/...`) is shared by NIGHTLY, stable and every dev build. Ask
`BuildStatePaths` (or the build's bundle id, `BuildIdentity`) for the path instead, and pass a Rust child its file
through `BuildStatePaths.environment`.

Usage: check-dev-build-state.py ROOT [--list] [--baseline FILE] [--update-baseline]

Reads Swift under Packages/macOS/CmuxNext/Sources and Rust under cmux-tui/crates (no test folders, no *Tests.swift
or *tests.rs; lines that start with a comment do not count) in the tree at ROOT. Each file's matching lines are
counted against its row in ROOT's scripts/cmux-next/dev-build-state-baseline.tsv (else the one beside this script):
`path<TAB>count<TAB>reason`, the reviewed sites (per bundle id, a resolver, an input of this Mac, a remote
machine's path). A file with more matches than its row prints one `<path>:<line>: <finding>` per match and the
check exits 1. Only rises are judged: the pre-push gate's trees hold the changed files only, so a missing file
says nothing. `--list` prints every match; `--update-baseline` rewrites the counts, keeping the reasons.
"""
from __future__ import annotations

import multiprocessing
import os
import re
import sys
import threading
from pathlib import Path

HERE = Path(__file__).resolve().parent
BASELINE = HERE / "dev-build-state-baseline.tsv"
SCOPES = (("Packages/macOS/CmuxNext/Sources", ".swift"), ("cmux-tui/crates", ".rs"))
PRUNE = {"target", ".build", "tests", "Tests", "node_modules", "fixtures", "benches"}
COMMENT = re.compile(r"^\s*(//|/\*|\*(\s|$)|#)")

RULES: tuple[tuple[str, str, re.Pattern[str]], ...] = (
    ("both", "a ~/.config/cmux path every build shares: ask BuildStatePaths", re.compile(r"\.config/cmux\b")),
    ("swift", "an Application Support or Caches folder outside the build's bundle id: ask BuildStatePaths or name the bundle id",
     re.compile(r"urls\(for:\s*\.(applicationSupportDirectory|cachesDirectory)\b")),
    ("swift", "a fixed UserDefaults suite: another build's preferences", re.compile(r"UserDefaults\(suiteName:\s*\"")),
    ("swift", "a fixed Keychain service: name it after the bundle id",
     re.compile(r"kSecAttrService as String:\s*\"|static let service\s*=\s*\"")),
    ("swift", "a ~/.cmux path every build shares: ask BuildIdentity or BuildStatePaths",
     re.compile(r"homeDirectoryForCurrentUser\s*\.\s*appending(PathComponent)?\(\s*(path:\s*)?\"\.cmux")),
)


_CONFIG_CMUX_B = b".config" + b"/cmux"
_SWIFT_NEEDLES_B = (
    _CONFIG_CMUX_B,
    b"urls(for:",
    b"UserDefaults(suiteName:",
    b"kSecAttrService as String:",
    b"static let service",
    b"homeDirectoryForCurrentUser",
)
_RUST_RULES = tuple((finding, pattern) for scope, finding, pattern in RULES if scope in ("both", "rust"))
_SWIFT_RULES = tuple((finding, pattern) for scope, finding, pattern in RULES if scope in ("both", "swift"))


def files(root: Path) -> list[str]:
    out: list[str] = []
    for scope, ext in SCOPES:
        base = root / scope
        if not base.is_dir():
            continue
        scope_clean = str(scope).strip("/")
        init_prefix = "" if not scope_clean or scope_clean == "." else f"{scope_clean}/"
        stack = [(os.fspath(base), init_prefix)]
        while stack:
            cur, rel_prefix = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name not in PRUNE:
                                    stack.append((entry.path, f"{rel_prefix}{name}/"))
                                continue
                        except OSError:
                            continue
                        if not name.endswith(ext) or name.endswith("Tests.swift") or name.endswith("tests.rs"):
                            continue
                        out.append(f"{rel_prefix}{name}")
            except OSError:
                pass
    return sorted(out)


def matches(root: Path, rel: str) -> list[tuple[int, str, str]]:
    is_swift = rel.endswith(".swift")
    found: list[tuple[int, str, str]] = []
    try:
        with open(os.path.join(str(root), rel), "rb") as handle:
            raw_b = handle.read()
    except OSError:
        return found
    if is_swift:
        if not any(n in raw_b for n in _SWIFT_NEEDLES_B):
            return found
        rules = _SWIFT_RULES
    else:
        if _CONFIG_CMUX_B not in raw_b:
            return found
        rules = _RUST_RULES
    text = raw_b.decode("utf-8", errors="replace")
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    for number, line in enumerate(text.splitlines(), 1):
        if COMMENT.match(line):
            continue
        for finding, pattern in rules:
            if pattern.search(line):
                found.append((number, finding, line.strip()))
                break
    return found


_DEV_BUILD_ROOT: Path | None = None


def _scan_dev_build_chunk(rels: list[str]) -> list[tuple[str, list[tuple[int, str, str]]]]:
    root = _DEV_BUILD_ROOT
    assert root is not None
    out: list[tuple[str, list[tuple[int, str, str]]]] = []
    for rel in rels:
        hits = matches(root, rel)
        if hits:
            out.append((rel, hits))
    return out


def read_baseline(path: Path) -> dict[str, tuple[int, str]]:
    rows: dict[str, tuple[int, str]] = {}
    if not path.is_file():
        return rows
    for raw in path.read_text(encoding="utf-8").splitlines():
        if not raw.strip() or raw.startswith("#"):
            continue
        parts = raw.split("\t")
        if len(parts) != 3 or not parts[1].isdigit() or not parts[2].strip():
            raise SystemExit(f"check-dev-build-state: bad baseline row: {raw}")
        if parts[0] in rows:
            raise SystemExit(f"check-dev-build-state: duplicate baseline row: {parts[0]}")
        rows[parts[0]] = (int(parts[1]), parts[2])
    return rows


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    flags = {a for a in argv if a.startswith("--")}
    baseline = BASELINE
    if "--baseline" in argv:
        baseline = Path(argv[argv.index("--baseline") + 1])
        args = [a for a in args if a != str(baseline)]
    root = Path(args[0]) if args else Path.cwd()
    if "--baseline" not in argv and (root / "scripts/cmux-next" / BASELINE.name).is_file():
        baseline = root / "scripts/cmux-next" / BASELINE.name  # the tree's own (each side of the gate)
    rows = read_baseline(baseline)
    all_files = files(root)
    workers = min(os.cpu_count() or 1, 8)
    global _DEV_BUILD_ROOT
    _DEV_BUILD_ROOT = root
    try:
        if (
            len(all_files) >= 256
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_dev_build_chunk", None) is _scan_dev_build_chunk
        ):
            chunk_size = max(64, (len(all_files) + workers * 4 - 1) // (workers * 4))
            chunks = [all_files[i:i + chunk_size] for i in range(0, len(all_files), chunk_size)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_dev_build_chunk, chunks)
                    pool.close()
                    pool.join()
            except (OSError, ValueError):
                parts = [_scan_dev_build_chunk(all_files)]
        else:
            parts = [_scan_dev_build_chunk(all_files)]
    finally:
        _DEV_BUILD_ROOT = None
    found = {rel: hits for part in parts for rel, hits in part}
    if "--list" in flags:
        for rel, hits in found.items():
            for number, finding, line in hits:
                print(f"{rel}:{number}: {line}")
        return 0
    if "--update-baseline" in flags:
        lines = ["# path\tcount\treason (check-dev-build-state.py: reviewed sites; a rise fails the pre-push gate)"]
        for rel, hits in found.items():
            reason = rows.get(rel, (0, "TODO: review"))[1]
            lines.append(f"{rel}\t{len(hits)}\t{reason}")
        baseline.write_text("\n".join(lines) + "\n", encoding="utf-8")
        return 0
    status = 0
    for rel, hits in found.items():
        limit = rows.get(rel, (0, ""))[0]
        if len(hits) > limit:
            status = 1
            for number, finding, line in hits:
                print(f"{rel}:{number}: {finding} ({len(hits)} in the file, {limit} reviewed in "
                      f"scripts/cmux-next/dev-build-state-baseline.tsv): {line[:160]}")
    if status:
        print("check-dev-build-state: a dev build must not share this path with NIGHTLY, stable or another tag "
              "(AGENTS.md \"Dev builds are separate\"); if it is safe (per bundle id, an input of this Mac, a remote "
              "machine's file), raise the file's row with the reason.")
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
