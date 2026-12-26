#!/usr/bin/env python3
"""APP-ID-SPECIAL-CASES ratchet (docs/app-store-platonic-ideal.md 5, phase 0).

Zero first-party privilege: Home, the App Store, Cloud, CodeRouter and every
other built-in app use only the public app platform, so native code never
branches on an app id. Each place where Swift or Rust product code names a
first-party app id is debt: a third-party app could not get the same behavior.

This guard counts string literals of first-party app ids in product code:
  - the manifest form `"cmux/<name>"` and the namespace form `"cmux.<name>"`
    for every app in first-party-apps/ (the namespace form only as a whole
    literal, so op names such as "cmux.home.open" are not counted);
  - Swift under Packages/macOS/CmuxNext/Sources, Rust under cmux-tui/crates/*/src;
  - not tests, not first-party-apps/ itself, not comments.

Existing sites are listed in scripts/cmux-next/app-id-special-cases-baseline.tsv
with the number of literals per FILE. A file with more literals than its row,
or with literals and no row, fails: a special case moved out of one file cannot
come back in another. A file with fewer only prints a note to lower the row
(exit 0), because the pre-push gate judges the push against the installed copy
of this baseline.

It runs in the local pre-push gate (prepush-gate.py), which refuses a push
whose tree has a finding the base tree did not have. An error in the guard
itself prints a warning and passes (fail open). Tested by
scripts/cmux-next/tests/check-app-id-special-cases.test.sh.

Usage: scripts/cmux-next/check-app-id-special-cases.py [repo-root] [--list] [--write-baseline]
  --list            print every counted literal and exit 0.
  --write-baseline  rewrite the baseline from the tree (only to lower rows or
                    to seed it; a raise needs a reviewed reason in the commit).
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import multiprocessing
import os
import re
import sys
import threading

BASELINE = "scripts/cmux-next/app-id-special-cases-baseline.tsv"
SWIFT_ROOT = "Packages/macOS/CmuxNext/Sources"
RUST_ROOT = "cmux-tui/crates"
HEADER = "# path\tapp id literals\t(check-app-id-special-cases.py; the count only goes down)\n"
_SKIP_SWIFT_DIRS = frozenset(("target", "node_modules", ".build", "tests", "Tests"))
_SKIP_RUST_DIRS = frozenset(("target", ".build", "node_modules"))


def first_party_names(root: str) -> list[str]:
    folder = os.path.join(root, "first-party-apps")
    try:
        entries = sorted(os.listdir(folder))
    except OSError:
        return []
    return [name for name in entries if os.path.isdir(os.path.join(folder, name)) and re.fullmatch(r"[a-z][a-z0-9-]*", name)]


def literal_pattern(names: list[str]) -> re.Pattern[str] | None:
    if not names:
        return None
    alternation = "|".join(re.escape(n) for n in sorted(names, key=len, reverse=True))
    underscored = "|".join(re.escape(n.replace("-", "_")) for n in sorted(names, key=len, reverse=True))
    return re.compile(rf'"(?:cmux/(?:{alternation})|cmux\.(?:{underscored}))"')


def strip_comment(line: str, rust_or_swift: bool = True) -> str:
    # A `//` outside a string ends the code on this line (good enough for a lint).
    out, in_string, i = [], False, 0
    while i < len(line):
        c = line[i]
        if c == "\\" and in_string:
            out.append(line[i:i + 2])
            i += 2
            continue
        if c == '"':
            in_string = not in_string
        if not in_string and line.startswith("//", i):
            break
        out.append(c)
        i += 1
    return "".join(out)


def is_test_path(path: str) -> bool:
    parts = path.split("/")
    name = parts[-1]
    return (
        "tests" in parts
        or "Tests" in parts
        or name.endswith("_tests.rs")
        or name.endswith("Tests.swift")
        or name == "tests.rs"
        or "/test_support" in path
    )


def load_test_modules():
    """rust_test_modules.py beside this file (a checkout's, or the installed copy's): `-I` puts no
    folder on sys.path. It names the files a `#[cfg(test)] mod name;` makes test code."""
    here = os.path.dirname(os.path.abspath(__file__))
    spec = importlib.util.spec_from_file_location("rust_test_modules", os.path.join(here, "rust_test_modules.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _walk_swift(root: str) -> list[tuple[str, str]]:
    top = os.path.join(root, SWIFT_ROOT)
    if not os.path.isdir(top):
        return []
    out: list[tuple[str, str]] = []
    stack: list[tuple[str, str]] = [(top, SWIFT_ROOT)]
    skip = _SKIP_SWIFT_DIRS
    while stack:
        cur, rel_dir = stack.pop()
        subdirs: list[tuple[str, str]] = []
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    rel = f"{rel_dir}/{name}"
                    if is_dir:
                        if name not in skip and not entry.is_symlink():
                            subdirs.append((entry.path, rel))
                    elif name.endswith(".swift"):
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        if not is_test_path(rel):
                            out.append((rel, entry.path))
        except OSError:
            continue
        if subdirs:
            stack.extend(reversed(subdirs))
    return out


def _walk_rust(root: str, rtm) -> tuple[list[tuple[str, str, bool]], object]:
    """Single symlink-safe walk of RUST_ROOT for both rust_test_modules and product candidates."""
    top = os.path.join(root, RUST_ROOT)
    modules = rtm.TestModules()
    if not os.path.isdir(top):
        return [], modules
    out: list[tuple[str, str, bool]] = []
    # (abs_dir, rel_dir, in_tests_dir, under_src)
    stack: list[tuple[str, str, bool, bool]] = [(top, RUST_ROOT, False, False)]
    skip = _SKIP_RUST_DIRS
    is_test_name = rtm.is_test_name
    module_folder = rtm.module_folder
    while stack:
        cur, rel_dir, in_tests_dir, under_src = stack.pop()
        subdirs: list[tuple[str, str, bool, bool]] = []
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    rel = f"{rel_dir}/{name}"
                    if is_dir:
                        if name not in skip and not name.startswith(".") and not entry.is_symlink():
                            subdirs.append((
                                entry.path,
                                rel,
                                in_tests_dir or name in ("tests", "Tests"),
                                under_src or name == "src",
                            ))
                    elif name.endswith(".rs"):
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        if is_test_name(name):
                            modules._add_folder(module_folder(entry.path))
                        else:
                            is_candidate = not in_tests_dir and under_src and not is_test_path(rel)
                            out.append((rel, entry.path, is_candidate))
        except OSError:
            continue
        if subdirs:
            stack.extend(reversed(subdirs))
    return out, modules


def product_files(root: str) -> list[str]:
    found = [rel for rel, _ in _walk_swift(root)]
    top = os.path.join(root, RUST_ROOT)
    if os.path.isdir(top):
        rtm = load_test_modules()
        test_modules = rtm.scan(top)
        rust_items, _ = _walk_rust(root, rtm)
        for rel, full_path, is_candidate in rust_items:
            if is_candidate and not test_modules.contains(full_path):
                found.append(rel)
    return sorted(found)


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    else:
        pool.close()
        pool.join()


_APP_ID_WORK: list[tuple[str, str, bool, bool]] = []
_APP_ID_PATTERN: re.Pattern[str] | None = None
_APP_ID_RTM = None


def _scan_lines(raw_bytes: bytes, is_rust: bool, pattern: re.Pattern[str]) -> list[tuple[int, str]]:
    lines = io.TextIOWrapper(io.BytesIO(raw_bytes), encoding="utf-8", errors="replace").readlines()
    file_hits: list[tuple[int, str]] = []
    in_test_module = False
    for number, raw in enumerate(lines, 1):
        if is_rust and raw.lstrip().startswith("#[cfg(test)]"):
            in_test_module = True
        if in_test_module:
            continue
        if '"cmux/' not in raw and '"cmux.' not in raw:
            continue
        stripped = raw.strip()
        if stripped.startswith(("//", "///", "*", "/*")):
            continue
        for match in pattern.finditer(strip_comment(raw)):
            file_hits.append((number, match.group(0)))
    return file_hits


def _scan_app_id_slice(
    bounds: tuple[int, int],
) -> tuple[list[tuple[str, bool, list[tuple[int, str]]]], set[str], set[str]]:
    start, end = bounds
    work = _APP_ID_WORK
    pattern = _APP_ID_PATTERN
    rtm = _APP_ID_RTM
    local_tm = rtm.TestModules() if rtm is not None else None
    found: list[tuple[str, bool, list[tuple[int, str]]]] = []
    for i in range(start, end):
        rel, full_path, is_rust, is_candidate = work[i]
        try:
            with open(full_path, "rb") as f:
                raw_bytes = f.read()
        except OSError:
            continue
        if is_rust and local_tm is not None and b"#[cfg(" in raw_bytes and b"mod " in raw_bytes:
            local_tm._add_decls(full_path, raw_bytes.decode("utf-8", errors="replace"))
        if is_candidate and (b'"cmux/' in raw_bytes or b'"cmux.' in raw_bytes):
            file_hits = _scan_lines(raw_bytes, is_rust, pattern)
            if file_hits:
                found.append((rel, is_rust, file_hits))
    if local_tm is not None:
        return found, local_tm.files, local_tm.folders
    return found, set(), set()


def count(root: str) -> dict[str, list[tuple[int, str]]]:
    pattern = literal_pattern(first_party_names(root))
    if pattern is None:
        return {}
    swift_items = _walk_swift(root)
    rust_top = os.path.join(root, RUST_ROOT)
    rtm = load_test_modules() if os.path.isdir(rust_top) else None
    if rtm is not None:
        rust_items, modules = _walk_rust(root, rtm)
    else:
        rust_items, modules = [], None

    work: list[tuple[str, str, bool, bool]] = [(rel, full, False, True) for rel, full in swift_items]
    work.extend((rel, full, True, is_cand) for rel, full, is_cand in rust_items)
    if not work:
        return {}

    global _APP_ID_WORK, _APP_ID_PATTERN, _APP_ID_RTM
    _APP_ID_WORK = work
    _APP_ID_PATTERN = pattern
    _APP_ID_RTM = rtm
    try:
        n_items = len(work)
        workers = min(os.cpu_count() or 1, 8)
        if (
            n_items >= 256
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_app_id_slice", None) is _scan_app_id_slice
        ):
            chunk_size = max(128, (n_items + workers * 2 - 1) // (workers * 2))
            slices = [(i, min(i + chunk_size, n_items)) for i in range(0, n_items, chunk_size)]
            try:
                with _managed_fork_pool(workers) as pool:
                    batches = list(pool.map(_scan_app_id_slice, slices))
            except (OSError, ValueError):
                batches = [_scan_app_id_slice((0, n_items))]
        else:
            batches = [_scan_app_id_slice((0, n_items))]
    finally:
        _APP_ID_WORK = []
        _APP_ID_PATTERN = None
        _APP_ID_RTM = None

    raw_hits: list[tuple[str, bool, list[tuple[int, str]]]] = []
    for batch_hits, tm_files, tm_folders in batches:
        if batch_hits:
            raw_hits.extend(batch_hits)
        if modules is not None:
            if tm_files:
                modules.files.update(tm_files)
            for folder in tm_folders:
                modules._add_folder(folder)

    hits: dict[str, list[tuple[int, str]]] = {}
    for rel, is_rust, file_hits in sorted(raw_hits, key=lambda item: item[0]):
        if is_rust and modules is not None and modules.contains(os.path.join(root, rel)):
            continue
        hits[rel] = file_hits
    return hits


def read_baseline(root: str) -> dict[str, int]:
    rows: dict[str, int] = {}
    try:
        with open(os.path.join(root, BASELINE), encoding="utf-8") as f:
            for line in f:
                if not line.strip() or line.startswith("#"):
                    continue
                path, number, *_ = line.rstrip("\n").split("\t")
                rows[path] = int(number)
    except FileNotFoundError:
        pass
    return rows


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    root = os.path.abspath(args[0] if args else os.getcwd())
    hits = count(root)
    if "--list" in argv:
        for path, found in sorted(hits.items()):
            for number, literal in found:
                print(f"{path}:{number}: {literal}")
        print(f"check-app-id-special-cases: {sum(len(v) for v in hits.values())} literal(s) in {len(hits)} file(s)")
        return 0
    if "--write-baseline" in argv:
        with open(os.path.join(root, BASELINE), "w", encoding="utf-8") as f:
            f.write(HEADER)
            for path, found in sorted(hits.items()):
                f.write(f"{path}\t{len(found)}\n")
        print(f"check-app-id-special-cases: wrote {BASELINE} ({len(hits)} file(s))")
        return 0
    baseline = read_baseline(root)
    failed = False
    for path, found in sorted(hits.items()):
        allowed = baseline.get(path, 0)
        if len(found) > allowed:
            failed = True
            print(
                f"check-app-id-special-cases: {path} names first-party app ids {len(found)} time(s), baseline {allowed}. "
                "Native code must not branch on an app id (zero first-party privilege, docs/app-store-platonic-ideal.md 5): "
                "read the behavior from the manifest (presentation, implements) instead.",
                file=sys.stderr,
            )
            for number, literal in found:
                print(f"  {path}:{number}: {literal}", file=sys.stderr)
    for path, allowed in sorted(baseline.items()):
        now = len(hits.get(path, []))
        if now < allowed:
            print(f"check-app-id-special-cases: note: {path} has {now} (baseline {allowed}); lower its row with --write-baseline")
    if failed:
        return 1
    total = sum(len(v) for v in hits.values())
    print(f"check-app-id-special-cases: ok ({total} baselined literal(s) in {len(hits)} file(s))")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception as error:  # fail open: a bug in the guard must not block every push
        print(f"check-app-id-special-cases: warning: the guard failed ({error}); passing", file=sys.stderr)
        sys.exit(0)
