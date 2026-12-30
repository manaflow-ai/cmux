#!/usr/bin/env python3
"""Every on-disk format a build leaves for the next build ships its migration.

Leo, 2026-11-24 (ask-1f9e8b7422): "we need to make sure in the future these kinds of cutovers always
have proper migrations. in the future." And 2026-11-25: "we need to not only build, but use."

Four kinds of stored data cross an update, and this one check covers each:

  cmux-tui    Rust `const *VERSION: uN = N;` under cmux-tui/crates/*/src (the acpmux store, terminal and
              agent hosts, caches): registry cmux-tui/persisted-formats/formats.toml.
  app         Swift `static let <x>Version = N` under Packages/*/*/Sources and cmux-next-ios/*/Sources
              (the app's snapshots, stores, records), and TypeScript `const *_VERSION = N` under
              webviews/src: registry persisted-formats/formats.toml, `[[format]]` entries.
  webviews    Every localStorage/sessionStorage key webviews/src names: the same registry's
              `[[storage_key]]` entries. A key's data is lost the moment the code stops naming it.
  settings    schemas/settings/published-keys.txt only grows and retired-keys.json never loses an entry
              (the migration table cmux-config applies); cmux-config's
              cmux_next_persisted_settings_keys test checks each key is a live row or retired; this PR check
              enforces the same rule before publication.

Each registry's header says what its policies mean. This check reads them at HEAD and at the base commit
and fails when:

  - a registered `file` or `const` is gone, or a policy is missing what it needs (`why`, `fixtures`,
    `test`, `floor`);
  - a stored-format version constant is not registered;
  - a `migrate` format has no fixture for its current version, or its `test` cannot be found;
  - a fixture the base had is edited or deleted, other than below a `floor` this change raises;
  - a version constant goes down;
  - an `unreviewed` entry is new, or an unreviewed format's version changes (give it a policy first);
  - a `migrate` entry does not say what an older build does with the newer data (`downgrade` = reads, refuses or one-way, with a `downgrade_note`; one-way also
    names its `backup`): a rollback (RFD persisted-format-migrations) must not lose work;
  - a webviews storage key is not registered, a registered key is no longer named by the code without
    `retired` saying why losing its data is fine, a retired key comes back, or an entry is deleted;
  - a published settings key or a retired-keys.json entry the base had is gone;
  - a live settings row is missing from published-keys.txt, or a published key is neither live nor retired.

The tests a registry names load every fixture through the real reader; this script checks what they
cannot see: the base.

  python3 scripts/ci/persisted_formats.py [--root DIR] [--base REV]

The base defaults to $GITHUB_BASE_SHA, else HEAD^1 (CI's merge commit). A base without a registry
(the change that adds it) skips that registry's comparisons.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import subprocess
import sys
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

TUI = "cmux-tui"
REGISTRY = f"{TUI}/persisted-formats/formats.toml"
FIXTURES = f"{TUI}/persisted-formats"
APP_REGISTRY = "persisted-formats/formats.toml"
APP_FIXTURES = "persisted-formats"
WEBVIEWS = "webviews/src"
PUBLISHED_KEYS = "schemas/settings/published-keys.txt"
RETIRED_KEYS = "schemas/settings/retired-keys.json"
SETTINGS_SCHEMA = "schemas/settings/settings-schema.json"
POLICIES = ("migrate", "rebuild", "unreviewed")
# What an older build does with data a newer build wrote (a rollback). reads: it opens it and keeps what it can
# not decode; refuses: it declines to open it and leaves it as it is; one-way: the newer build changed it in place
# and keeps `backup`, which the rollback restores.
DOWNGRADES = ("reads", "refuses", "one-way")
CONST_RE = re.compile(r"^\s*(?:pub(?:\([a-z]+\))?\s+)?const\s+([A-Z0-9_]*VERSION[A-Z0-9_]*)\s*:\s*u\d+\s*=\s*(\d+)\s*;", re.M)
SWIFT_RE = re.compile(r"^\s*(?:(?:public|package|internal|private|fileprivate|nonisolated)\s+)*static\s+let\s+"
                      r"([a-z][A-Za-z0-9]*Version)\s*(?::\s*U?Int\d*)?\s*=\s*(\d+)\s*$", re.M)
TS_RE = re.compile(r"^\s*(?:export\s+)?const\s+([A-Z0-9_]*VERSION)\s*(?::\s*number)?\s*=\s*(\d+)\s*;?\s*$", re.M)
# Names that say the number is stored on disk; a wire, protocol or ABI version is not.
STORED = re.compile(r"RECORD|FORMAT|SCHEMA|STATE|STORE|JOURNAL|CACHE|SNAPSHOT|DB_|FILE|LEDGER|MANIFEST|INDEX")
NOT_STORED = re.compile(r"ABI|PROTOCOL|WIRE")
FIXTURE_RE = re.compile(r"v(\d+)(?:-(\d+))?\.json")
# A webviews storage key: a `cmux.` string held by a *Key/*KEY/*Prefix constant, or any string literal
# handed straight to localStorage/sessionStorage.
STORAGE_CONST_RE = re.compile(r"(?:const|let)\s+\w*(?:[Kk]ey|KEY|[Pp]refix|PREFIX)\w*\s*(?::\s*string)?\s*=\s*"
                              r"[\"'`](cmux\.[A-Za-z0-9_.:\-/]+)[\"'`]")
STORAGE_CALL_RE = re.compile(r"(?:localStorage|sessionStorage)\.(?:getItem|setItem|removeItem)\(\s*"
                             r"[\"'`]([^\"'`$\s]+)[\"'`]")


def git(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True)


def show(root: Path, rev: str, path: str) -> str | None:
    out = git(root, "show", f"{rev}:{path}")
    return out.stdout if out.returncode == 0 else None


def show_many(root: Path, rev: str, paths: list[str]) -> dict[str, str | None]:
    """Reads many `<rev>:<path>` blobs in one `git cat-file --batch` call instead of spawning `git show` per path."""
    unique = list(dict.fromkeys(paths))
    if not unique:
        return {}
    batch_paths = [p for p in unique if "\n" not in p and "\r" not in p]
    result: dict[str, str | None] = {}
    if batch_paths:
        payload = "".join(f"{rev}:{p}\n" for p in batch_paths).encode("utf-8")
        proc = subprocess.run(["git", "-C", str(root), "cat-file", "--batch"], input=payload, capture_output=True)
        if proc.returncode != 0:
            for p in batch_paths:
                result[p] = show(root, rev, p)
        else:
            stdout = proc.stdout
            pos = 0
            n = len(stdout)
            for p in batch_paths:
                if pos >= n:
                    result[p] = None
                    continue
                nl = stdout.find(b"\n", pos)
                if nl < 0:
                    result[p] = None
                    pos = n
                    continue
                header = stdout[pos:nl]
                pos = nl + 1
                parts = header.split(b" ")
                if len(parts) == 3 and parts[1] in (b"blob", b"tree", b"commit", b"tag") and parts[2].isdigit():
                    size = int(parts[2])
                    body = stdout[pos:pos + size]
                    pos += size + 1
                    if parts[1] == b"blob":
                        result[p] = body.decode("utf-8", errors="replace").replace("\r\n", "\n").replace("\r", "\n")
                    else:
                        result[p] = None
                else:
                    result[p] = None
    for p in unique:
        if p not in result:
            result[p] = show(root, rev, p)
    return result


def list_base_fixtures(root: Path, base: str, folders: list[str]) -> dict[str, list[str]]:
    """Direct child file names in each fixture folder at `base`, in one `git ls-tree -r -z` call."""
    unique = list(dict.fromkeys(f.rstrip("/") for f in folders if f))
    if not unique:
        return {}
    proc = subprocess.run(
        ["git", "-C", str(root), "ls-tree", "-r", "--name-only", "-z", base, "--", *unique],
        capture_output=True,
    )
    if proc.returncode != 0:
        return {f: [] for f in unique}
    by_folder: dict[str, list[str]] = {f: [] for f in unique}
    for raw in proc.stdout.split(b"\0"):
        if not raw:
            continue
        rel = raw.decode("utf-8", errors="replace")
        folder, sep, name = rel.rpartition("/")
        if sep and folder in by_folder and name:
            by_folder[folder].append(name)
    return by_folder


def read(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None


def pattern_for(file: str) -> re.Pattern[str]:
    return SWIFT_RE if file.endswith(".swift") else TS_RE if file.endswith((".ts", ".tsx")) else CONST_RE


def const_value(text: str | None, name: str, pattern: re.Pattern[str] = CONST_RE) -> int | None:
    if text is None:
        return None
    for found, value in pattern.findall(text):
        if found == name:
            return int(value)
    return None


def is_test_path(rel: str) -> bool:
    name = rel.rsplit("/", 1)[-1]
    stem = name.split(".", 1)[0]
    return ("/tests/" in rel or "/Tests/" in rel or "/__tests__/" in rel or stem.endswith(("_test", "_tests"))
            or stem in ("tests", "test") or ".test." in name or ".spec." in name or "/fixtures/" in rel)


def stored_name(name: str) -> bool:
    upper = re.sub(r"(?<=[a-z0-9])(?=[A-Z])", "_", name).upper()
    return bool(STORED.search(upper)) and not NOT_STORED.search(upper)


def grep_files(root: Path, regex: str, globs: tuple[str, ...]) -> list[Path]:
    """The files under `globs` (tracked or not) with a line matching `regex`, through git grep: reading
    every source file is slow on a large tree, and only a few hold a version constant or a storage key."""
    out = git(root, "grep", "--untracked", "-l", "-I", "-E", regex, "--", *(f":(glob){g}" for g in globs))
    if out.returncode not in (0, 1):
        return sorted({p for g in globs for p in root.glob(g)})
    return sorted(root / line for line in out.stdout.splitlines() if line)


def grep_lines(root: Path, regex: str, globs: tuple[str, ...]) -> dict[str, list[str]] | None:
    """Maps repo-relative path -> matching lines via `git grep --untracked -z -I -E` (None if git grep unavailable)."""
    out = git(root, "grep", "--untracked", "-z", "-I", "-E", regex, "--", *(f":(glob){g}" for g in globs))
    if out.returncode not in (0, 1):
        return None
    by_file: dict[str, list[str]] = {}
    for entry in out.stdout.splitlines():
        rel, sep, line = entry.partition("\0")
        if sep:
            by_file.setdefault(rel, []).append(line)
    return by_file


def _extract_versions(root: Path, rel: str, lines: list[str], pattern: re.Pattern[str]) -> list[str]:
    """Extracts version constant names from grep-matched lines, reading the file only if a declaration wraps lines."""
    names: list[str] = []
    needs_file = False
    for line in lines:
        matches = pattern.findall(line)
        if matches:
            names.extend(name for name, _ in matches)
        else:
            stripped = line.lstrip()
            if not stripped.startswith(("//", "/*", "*", "#")):
                needs_file = True
                break
    if needs_file:
        return [name for name, _ in pattern.findall(read(root / rel) or "")]
    return names


def scan_tui(root: Path) -> set[tuple[str, str]]:
    """(file under cmux-tui, const) for every stored-data version constant in crate sources."""
    globs = (f"{TUI}/crates/*/src/**/*.rs",)
    prefix = f"{TUI}/"
    found = set()
    by_file = grep_lines(root, r"const +[A-Z0-9_]*VERSION", globs)
    if by_file is None:
        for path in grep_files(root, r"const +[A-Z0-9_]*VERSION", globs):
            rel = path.relative_to(root / TUI).as_posix()
            if is_test_path(rel):
                continue
            for name, _ in CONST_RE.findall(read(path) or ""):
                if STORED.search(name) and not NOT_STORED.search(name):
                    found.add((rel, name))
        return found
    for repo_rel, lines in by_file.items():
        if not repo_rel.startswith(prefix):
            continue
        rel = repo_rel[len(prefix):]
        if is_test_path(rel):
            continue
        for name in _extract_versions(root, repo_rel, lines, CONST_RE):
            if STORED.search(name) and not NOT_STORED.search(name):
                found.add((rel, name))
    return found


scan_constants = scan_tui


SWIFT_GLOBS = ("Packages/*/*/Sources/**/*.swift", "cmux-next-ios/*/Sources/**/*.swift")
WEB_GLOBS = (f"{WEBVIEWS}/**/*.ts", f"{WEBVIEWS}/**/*.tsx")


def app_sources(root: Path, regex: str, globs: tuple[str, ...]) -> list[Path]:
    return [p for p in grep_files(root, regex, globs)
            if not is_test_path(p.relative_to(root).as_posix()) and "node_modules" not in p.parts]


def _scan_app_globs(root: Path, regex: str, globs: tuple[str, ...]) -> set[tuple[str, str]]:
    found: set[tuple[str, str]] = set()
    by_file = grep_lines(root, regex, globs)
    if by_file is None:
        for path in app_sources(root, regex, globs):
            rel = path.relative_to(root).as_posix()
            for name, _ in pattern_for(rel).findall(read(path) or ""):
                if stored_name(name) or (rel.startswith(WEBVIEWS) and not NOT_STORED.search(name)):
                    found.add((rel, name))
        return found
    for rel, lines in by_file.items():
        if is_test_path(rel) or "node_modules" in Path(rel).parts:
            continue
        for name in _extract_versions(root, rel, lines, pattern_for(rel)):
            # A webviews `*_VERSION` constant is stored unless it says otherwise: pages keep their state in
            # storage, and their wire versions say PROTOCOL.
            if stored_name(name) or (rel.startswith(WEBVIEWS) and not NOT_STORED.search(name)):
                found.add((rel, name))
    return found


def scan_app(root: Path) -> set[tuple[str, str]]:
    """(repo-relative file, const) for every stored-data version constant in Swift and webviews sources."""
    return (_scan_app_globs(root, r"static +let +[a-z][A-Za-z0-9]*Version", SWIFT_GLOBS)
            | _scan_app_globs(root, r"const +[A-Z0-9_]*VERSION", WEB_GLOBS))


def web_sources(root: Path) -> dict[str, str]:
    """The webviews sources that could name a storage key: those with a `cmux.` string or a Storage call."""
    return {p.relative_to(root).as_posix(): read(p) or ""
            for p in app_sources(root, r"[\"'`]cmux[.]|(local|session)Storage[.]", WEB_GLOBS)}


def scan_storage_keys(sources: dict[str, str]) -> dict[str, str]:
    """Every storage key webviews/src names, to the first file naming it."""
    found: dict[str, str] = {}
    for rel, text in sorted(sources.items()):
        for key in [*STORAGE_CONST_RE.findall(text), *STORAGE_CALL_RE.findall(text)]:
            found.setdefault(key, rel)
    return found


def named(key: str, sources: dict[str, str], haystack: str | None = None) -> bool:
    q0, q1, q2 = f'"{key}', f"'{key}", f"`{key}"
    if haystack is not None and "\0" not in key:
        return q0 in haystack or q1 in haystack or q2 in haystack
    return any(q0 in text or q1 in text or q2 in text for text in sources.values())


@dataclass(frozen=True)
class Surface:
    registry: str
    prefix: str  # what an entry's `file` is relative to
    fixtures: str
    scan: Callable[[Path], set[tuple[str, str]]]
    test_hint: str


SURFACES = (
    Surface(REGISTRY, f"{TUI}/", FIXTURES, scan_tui, "a cmux_next_persisted_ test"),
    Surface(APP_REGISTRY, "", APP_FIXTURES, scan_app, "a test that loads every fixture"),
)


def fixture_version(name: str) -> tuple[int, int] | None:
    match = FIXTURE_RE.fullmatch(name)
    return (int(match[1]), int(match[2] or 1)) if match else None


def base_fixtures(root: Path, base: str, folder: str) -> dict[str, str]:
    out = git(root, "ls-tree", "--name-only", f"{base}:{folder}")
    if out.returncode != 0:
        return {}
    return {name: show(root, base, f"{folder}/{name}") or "" for name in out.stdout.split()}


def _test_scope_spec(surface: Surface, file: str) -> tuple[str, tuple[str, ...]]:
    """(human label, git-grep pathspecs) matching `test_files` for one migrate format."""
    parts = Path(file).parts
    if file.endswith(".rs"):
        crate = f"{surface.prefix}{parts[0]}/{parts[1]}"
        return crate, (f":(glob){crate}/**/*.rs",)
    if file.endswith(".swift") and "Sources" in parts:
        tests = f"{Path(*parts[:parts.index('Sources')]).as_posix()}/Tests"
        return tests, (f":(glob){tests}/**/*.swift",)
    return f"{WEBVIEWS} (*.test.ts)", (f":(glob){WEBVIEWS}/**/*.test.ts*", ":(exclude)**/node_modules/**")


def _find_migrate_tests(root: Path, scope_tests: dict[tuple[str, tuple[str, ...]], list[str]]) -> dict[tuple[str, str], bool]:
    """Checks all migrate test prefixes per scope via one `git grep --untracked -I -F -o -h` call each."""
    results: dict[tuple[str, str], bool] = {}

    def run_scope(item: tuple[tuple[str, tuple[str, ...]], list[str]]) -> list[tuple[tuple[str, str], bool]]:
        (where, globs), prefixes = item
        unique_prefixes = list(dict.fromkeys(prefixes))
        args = ["grep", "--untracked", "-I", "-F", "-o", "-h"]
        for p in unique_prefixes:
            args.extend(["-e", p])
        args.append("--")
        args.extend(globs)
        out = git(root, *args)
        if out.returncode not in (0, 1):
            return []
        matched = set(out.stdout.splitlines())
        return [((where, p), p in matched) for p in unique_prefixes]

    if not scope_tests:
        return results
    with ThreadPoolExecutor(max_workers=min(4, len(scope_tests))) as pool:
        for pairs in pool.map(run_scope, scope_tests.items()):
            for k, v in pairs:
                results[k] = v
    return results


def _preload_base(
    root: Path,
    base: str | None,
    registries: dict[str, dict],
) -> tuple[dict[str, str | None], dict[str, list[str]]]:
    if not base:
        return {}, {}
    paths: list[str] = [PUBLISHED_KEYS, RETIRED_KEYS]
    fixture_folders: list[str] = []
    for surface in SURFACES:
        paths.append(surface.registry)
        for entry in registries.get(surface.registry, {}).get("format", []):
            file = entry.get("file", "")
            if file:
                paths.append(f"{surface.prefix}{file}")
            if entry.get("policy") == "migrate" and entry.get("fixtures"):
                fixture_folders.append(f"{surface.fixtures}/{entry['fixtures']}")
    fixture_names = list_base_fixtures(root, base, fixture_folders)
    for folder, names in fixture_names.items():
        for name in names:
            paths.append(f"{folder}/{name}")
    return show_many(root, base, paths), fixture_names


def _cached_show(root: Path, base: str, rel: str, base_blobs: dict[str, str | None] | None) -> str | None:
    if base_blobs is not None and rel in base_blobs:
        return base_blobs[rel]
    return show(root, base, rel)


def check(root: Path, base: str | None) -> list[str]:
    registries: dict[str, dict] = {}
    for surface in SURFACES:
        registry_path = root / surface.registry
        if registry_path.is_file():
            registries[surface.registry] = tomllib.loads(registry_path.read_text(encoding="utf-8"))

    scope_tests: dict[tuple[str, tuple[str, ...]], list[str]] = {}
    for surface in SURFACES:
        for entry in registries.get(surface.registry, {}).get("format", []):
            if entry.get("policy") == "migrate" and entry.get("file") and entry.get("test"):
                scope_tests.setdefault(_test_scope_spec(surface, entry["file"]), []).append(entry["test"])

    with ThreadPoolExecutor(max_workers=6) as pool:
        tui_fut = pool.submit(scan_tui, root)
        swift_fut = pool.submit(_scan_app_globs, root, r"static +let +[a-z][A-Za-z0-9]*Version", SWIFT_GLOBS)
        web_ver_fut = pool.submit(_scan_app_globs, root, r"const +[A-Z0-9_]*VERSION", WEB_GLOBS)
        web_src_fut = pool.submit(web_sources, root)
        base_fut = pool.submit(_preload_base, root, base, registries)
        migrate_tests_fut = pool.submit(_find_migrate_tests, root, scope_tests)
        tui_scanned = tui_fut.result()
        app_scanned = swift_fut.result() | web_ver_fut.result()
        sources = web_src_fut.result()
        base_blobs, fixture_names = base_fut.result()
        migrate_tests = migrate_tests_fut.result()

    scanned_by_registry = {REGISTRY: tui_scanned, APP_REGISTRY: app_scanned}
    test_file_cache: dict[str, tuple[str, list[Path]]] = {}
    file_text_cache: dict[Path, str | None] = {}
    errors: list[str] = []
    for surface in SURFACES:
        errors += check_surface(
            root, base, surface,
            scanned=scanned_by_registry[surface.registry],
            registry_data=registries.get(surface.registry),
            base_blobs=base_blobs,
            fixture_names=fixture_names,
            migrate_tests=migrate_tests,
            test_file_cache=test_file_cache,
            file_text_cache=file_text_cache,
        )
    errors += check_storage_keys(
        root, base,
        sources=sources,
        registry_data=registries.get(APP_REGISTRY),
        base_blobs=base_blobs,
    )
    errors += check_settings(root, base, base_blobs=base_blobs)
    return errors


def check_surface(
    root: Path,
    base: str | None,
    surface: Surface,
    *,
    scanned: set[tuple[str, str]] | None = None,
    registry_data: dict | None = None,
    base_blobs: dict[str, str | None] | None = None,
    fixture_names: dict[str, list[str]] | None = None,
    migrate_tests: dict[tuple[str, str], bool] | None = None,
    test_file_cache: dict[str, tuple[str, list[Path]]] | None = None,
    file_text_cache: dict[Path, str | None] | None = None,
) -> list[str]:
    errors: list[str] = []
    registry_path = root / surface.registry
    if scanned is None:
        scanned = surface.scan(root)
    if registry_data is None:
        if not registry_path.is_file():
            return [f"{surface.registry}: missing"] if scanned or surface.registry == REGISTRY else []
        registry_data = tomllib.loads(registry_path.read_text(encoding="utf-8"))
    formats = registry_data.get("format", [])
    base_text = _cached_show(root, base, surface.registry, base_blobs) if base else None
    base_registry = tomllib.loads(base_text) if base_text else None
    base_formats = {(f["file"], f["const"]): f for f in base_registry.get("format", [])} if base_registry else None
    errors += check_unreviewed_ratchet(surface.registry, registry_data, base_registry)

    seen: set[tuple[str, str]] = set()
    for entry in formats:
        key = (entry.get("file", ""), entry.get("const", ""))
        label = f"{surface.registry}: {entry.get('name') or key}"
        if key in seen:
            errors.append(f"{label}: registered twice")
        seen.add(key)
        policy = entry.get("policy")
        if policy not in POLICIES:
            errors.append(f"{label}: policy must be one of {', '.join(POLICIES)}")
            continue
        pattern = pattern_for(key[0])
        current = const_value(read(root / surface.prefix / key[0]), key[1], pattern)
        if current is None:
            errors.append(f"{label}: no `const {key[1]}` version in {surface.prefix}{key[0]} (moved? update the entry)")
            continue
        old = base_formats.get(key) if base_formats is not None else None
        before = const_value(_cached_show(root, base, f"{surface.prefix}{key[0]}", base_blobs), key[1], pattern) if base else None
        if before is not None and current < before:
            errors.append(f"{label}: {key[1]} went down from {before} to {current}; an older build's data at "
                          f"{before} would read as {current}. Raise it past {before} instead")

        if policy == "rebuild" and not entry.get("why"):
            errors.append(f"{label}: a rebuild format says `why` losing it across an update costs no work")
        elif policy == "unreviewed":
            if base_formats is not None and (old is None or old.get("policy") != "unreviewed"):
                errors.append(f"{label}: a new entry cannot be unreviewed; give it `migrate` (with fixtures and a "
                              f"test) or `rebuild` (with a why)")
            if before is not None and current != before:
                errors.append(f"{label}: {key[1]} changed from {before} to {current} while the format is unreviewed. "
                              f"Say what an update does with the old data: policy `migrate` with fixtures of the old "
                              f"and new shapes and a test that loads them, or `rebuild` with a why")
            if entry.get("downgrade") is not None:
                errors += check_downgrade(entry, label, key[1], before, current, old, False)
        elif policy == "migrate":
            errors += check_migrate(
                root, base, surface, entry, label, current, old,
                base_blobs=base_blobs,
                fixture_names=fixture_names,
                migrate_tests=migrate_tests,
                test_file_cache=test_file_cache,
                file_text_cache=file_text_cache,
            )
            errors += check_downgrade(entry, label, key[1], before, current, old, base_formats is not None)

    if base_formats is not None:
        for key, old in sorted(base_formats.items()):
            if key not in seen and (root / surface.prefix / key[0]).is_file() and \
                    const_value(read(root / surface.prefix / key[0]), key[1], pattern_for(key[0])) is not None:
                errors.append(f"{surface.registry}: {old.get('name') or key}: entry deleted while "
                              f"{surface.prefix}{key[0]} still has {key[1]}")

    for rel, name in sorted(scanned - seen):
        errors.append(f"{surface.prefix}{rel}: {name} looks like a stored format's version and is not in "
                      f"{surface.registry}. Register it as `migrate` (fixtures + {surface.test_hint}) or `rebuild` "
                      f"(a why)")
    return errors


def check_unreviewed_ratchet(registry_name: str, registry: dict, base_registry: dict | None) -> list[str]:
    """`unreviewed_max` is a baseline that only goes down: no more unreviewed entries than it, never raised, and
    lowered to the count in the change that reviews one (ask-a2bdf9afb5)."""
    count = sum(1 for f in registry.get("format", []) if f.get("policy") == "unreviewed")
    limit = registry.get("unreviewed_max")
    if not isinstance(limit, int) or isinstance(limit, bool):
        return [f"{registry_name}: set `unreviewed_max = {count}` (the unreviewed count; it only goes down)"]
    errors = []
    base_limit = base_registry.get("unreviewed_max") if base_registry else None
    if isinstance(base_limit, int) and limit > base_limit:
        errors.append(f"{registry_name}: unreviewed_max went up from {base_limit} to {limit}; it only goes down. "
                      f"Review the format instead (`migrate` or `rebuild`)")
    if count > limit:
        errors.append(f"{registry_name}: {count} formats are unreviewed, more than unreviewed_max = {limit}")
    elif count < limit:
        errors.append(f"{registry_name}: {count} formats are unreviewed now; lower unreviewed_max from {limit} to "
                      f"{count} so the list cannot grow back")
    return errors


_SKIP_TEST_DIRS = frozenset({"node_modules", ".git", ".build", ".swiftpm", "target"})


def _scandir_test_files(root: Path, *, endswith: str = "", contains: str = "", name_contains: str = "") -> list[Path]:
    found: list[Path] = []
    if not root.is_dir():
        return found
    stack = [os.fspath(root)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in _SKIP_TEST_DIRS:
                                stack.append(entry.path)
                        else:
                            if endswith and not name.endswith(endswith):
                                continue
                            if contains and contains not in name:
                                continue
                            if name_contains and name_contains not in name:
                                continue
                            found.append(Path(entry.path))
                    except OSError:
                        continue
        except OSError:
            continue
    return found


def test_files(root: Path, surface: Surface, file: str) -> tuple[str, list[Path]]:
    """Where a migrate entry's test lives: its crate, its Swift package's Tests, or webviews' tests."""
    parts = Path(file).parts
    if file.endswith(".rs"):
        crate = root / surface.prefix / parts[0] / parts[1]
        return f"{surface.prefix}{parts[0]}/{parts[1]}", _scandir_test_files(crate, endswith=".rs")
    if file.endswith(".swift") and "Sources" in parts:
        package = Path(*parts[:parts.index("Sources")])
        return f"{package.as_posix()}/Tests", _scandir_test_files(root / package / "Tests", endswith=".swift")
    tests = _scandir_test_files(root / WEBVIEWS, contains=".ts", name_contains=".test.")
    return f"{WEBVIEWS} (*.test.ts)", tests


def check_downgrade(entry: dict, label: str, const: str, before: int | None, current: int, old: dict | None,
                    has_base: bool) -> list[str]:
    """Every migrate format says what an older build does with the newer data: a rollback reads it whether or not
    this change touched its shape (cmuxterm-hq#40664, class "persisted format without migration")."""
    downgrade = entry.get("downgrade")
    if downgrade is None:
        changed = has_base and (old is None or old.get("policy") != "migrate" or
                                (before is not None and current != before))
        if changed:
            why = (f"{const} changed from {before} to {current}" if before is not None and current != before
                   else "this entry is new as migrate")
        else:
            why = "a migrate format says what an older build does with the newer data"
        return [f"{label}: {why}; say what an older build does with the newer data after a rollback: "
                f"`downgrade` = {', '.join(DOWNGRADES)} with a `downgrade_note` (one-way also names `backup`)"]
    errors = []
    if downgrade not in DOWNGRADES:
        errors.append(f"{label}: downgrade must be one of {', '.join(DOWNGRADES)}")
    if not str(entry.get("downgrade_note") or "").strip():
        errors.append(f"{label}: a downgrade says how in `downgrade_note`")
    if downgrade == "one-way" and not str(entry.get("backup") or "").strip():
        errors.append(f"{label}: a one-way downgrade names the `backup` a rollback restores")
    return errors


def check_migrate(
    root: Path,
    base: str | None,
    surface: Surface,
    entry: dict,
    label: str,
    current: int,
    old: dict | None,
    *,
    base_blobs: dict[str, str | None] | None = None,
    fixture_names: dict[str, list[str]] | None = None,
    migrate_tests: dict[tuple[str, str], bool] | None = None,
    test_file_cache: dict[str, tuple[str, list[Path]]] | None = None,
    file_text_cache: dict[Path, str | None] | None = None,
) -> list[str]:
    errors = []
    folder, test, floor = entry.get("fixtures"), entry.get("test"), entry.get("floor")
    if not folder or not test or not isinstance(floor, int):
        return [f"{label}: a migrate format names `fixtures`, `test` and `floor`"]
    fixtures = f"{surface.fixtures}/{folder}"
    directory = root / fixtures
    versions = {name: fixture_version(name) for name in os.listdir(directory)} if directory.is_dir() else {}
    for name, version in versions.items():
        if version is None:
            errors.append(f"{fixtures}/{name}: a fixture is named v<N>.json or v<N>-<rev>.json")
    if not any(v and v[0] == current for v in versions.values()):
        errors.append(f"{label}: no fixture of version {current} in {fixtures}; add v{current}.json, "
                      f"a record exactly as this build writes it")
    if floor > current:
        errors.append(f"{label}: floor {floor} is above the current version {current}")
    where, _ = _test_scope_spec(surface, entry["file"])
    if migrate_tests is not None and (where, test) in migrate_tests:
        found_test = migrate_tests[(where, test)]
    else:
        if test_file_cache is not None and where in test_file_cache:
            where, files = test_file_cache[where]
        else:
            where, files = test_files(root, surface, entry["file"])
            if test_file_cache is not None:
                test_file_cache[where] = (where, files)
        found_test = False
        for p in files:
            if file_text_cache is not None:
                if p not in file_text_cache:
                    file_text_cache[p] = read(p)
                text = file_text_cache[p]
            else:
                text = read(p)
            if test in (text or ""):
                found_test = True
                break
    if not found_test:
        errors.append(f"{label}: no test `{test}*` in {where}")
    if base:
        old_floor = old.get("floor", floor) if old and old.get("policy") == "migrate" else floor
        if fixture_names is not None and fixtures in fixture_names:
            old_fixtures = {
                name: (_cached_show(root, base, f"{fixtures}/{name}", base_blobs) or "")
                for name in fixture_names[fixtures]
            }
        else:
            old_fixtures = base_fixtures(root, base, fixtures)
        for name, text in old_fixtures.items():
            version = fixture_version(name)
            dropped = version is not None and version[0] < floor and floor > old_floor
            path = directory / name
            if dropped:
                continue
            if not path.is_file():
                errors.append(f"{fixtures}/{name}: deleted. Data that shape is still on someone's disk; "
                              f"stop reading it only by raising `floor` past v{version[0] if version else '?'} "
                              f"in the same change")
            elif path.read_text(encoding="utf-8") != text:
                errors.append(f"{fixtures}/{name}: edited. A fixture is what an older build wrote and never "
                              f"changes; add the new shape as a new v<N>-<rev>.json")
    return errors


def check_storage_keys(
    root: Path,
    base: str | None,
    *,
    sources: dict[str, str] | None = None,
    registry_data: dict | None = None,
    base_blobs: dict[str, str | None] | None = None,
) -> list[str]:
    if sources is None:
        sources = web_sources(root)
    scanned = scan_storage_keys(sources)
    registry_path = root / APP_REGISTRY
    if registry_data is None:
        if not registry_path.is_file():
            return [f"{APP_REGISTRY}: missing (webviews storage keys)"] if scanned else []
        registry_data = tomllib.loads(registry_path.read_text(encoding="utf-8"))
    entries = registry_data.get("storage_key", [])
    base_text = _cached_show(root, base, APP_REGISTRY, base_blobs) if base else None
    base_keys = {e["key"]: e for e in tomllib.loads(base_text).get("storage_key", [])} if base_text else {}
    haystack = "\0".join(sources.values())
    errors: list[str] = []
    seen: set[str] = set()
    for entry in entries:
        key = entry.get("key", "")
        label = f"{APP_REGISTRY}: storage key {key!r}"
        if key in seen:
            errors.append(f"{label}: registered twice")
        seen.add(key)
        retired = entry.get("retired")
        if retired is not None and not (isinstance(retired, str) and retired.strip()):
            errors.append(f"{label}: `retired` says why losing what the key held costs no work")
        if named(key, sources, haystack):
            if retired:
                errors.append(f"{label}: retired, and {WEBVIEWS} names it again. Never reuse a retired key: an "
                              f"older build's data under it has another shape; pick a new key")
        elif not retired:
            errors.append(f"{label}: {WEBVIEWS} no longer names it, so what it held is gone after the update. "
                          f"Keep reading it once and move its value to the new key (the migration), or mark the "
                          f"entry `retired = \"why losing it costs no work\"`")
    for key in sorted(set(base_keys) - seen):
        errors.append(f"{APP_REGISTRY}: storage key {key!r}: entry deleted; entries are never deleted, mark it "
                      f"`retired` instead")
    for key, rel in sorted(scanned.items()):
        if key not in seen:
            errors.append(f"{rel}: storage key {key!r} is not in {APP_REGISTRY}; add a [[storage_key]] entry")
    return errors


def published_keys(text: str | None) -> set[str]:
    return {line.strip() for line in (text or "").splitlines() if line.strip() and not line.startswith("#")}


def retired_settings(text: str | None) -> set[str]:
    try:
        return {entry["key"] for entry in json.loads(text or "{}").get("retired", [])}
    except (ValueError, KeyError, TypeError, AttributeError):
        return set()


def live_settings(text: str | None) -> set[str] | None:
    """The setting rows in the checked-in schema export.

    Older fixture repositories used by this check predate the schema export, so a missing
    file means there is no live-row assertion to make. A present file is authoritative and
    malformed JSON should fail the check rather than silently weakening it.
    """
    if text is None:
        return None
    data = json.loads(text)
    return {row["key"] for row in data.get("rows", []) if isinstance(row, dict) and isinstance(row.get("key"), str)}


def check_settings(
    root: Path,
    base: str | None,
    *,
    base_blobs: dict[str, str | None] | None = None,
) -> list[str]:
    if not base:
        return []
    errors = []
    base_published = _cached_show(root, base, PUBLISHED_KEYS, base_blobs)
    base_retired = _cached_show(root, base, RETIRED_KEYS, base_blobs)
    for key in sorted(published_keys(base_published) - published_keys(read(root / PUBLISHED_KEYS))):
        errors.append(f"{PUBLISHED_KEYS}: {key} removed. The record only grows: a key that is no longer a row "
                      f"gets an entry in {RETIRED_KEYS} (replaced_by for a rename, the migration) and stays here")
    for key in sorted(retired_settings(base_retired) - retired_settings(read(root / RETIRED_KEYS))):
        errors.append(f"{RETIRED_KEYS}: {key} removed. An entry is never deleted: it is how an old cmux-next.json, "
                      f"setup or theme naming the key migrates")
    # The Rust cmux-config test catches this in the daemon suite, but that suite runs after
    # publication for feat-cmux-next. Keep the same invariant in the PR's routed check so a
    # removed row or an unrecorded new row fails before a publisher can serve the tree.
    live = live_settings(read(root / SETTINGS_SCHEMA))
    published = published_keys(read(root / PUBLISHED_KEYS))
    retired = retired_settings(read(root / RETIRED_KEYS))
    if live is not None:
        for key in sorted(published - live - retired):
            errors.append(f"{SETTINGS_SCHEMA}: {key} removed without a retired-keys.json entry; add {{key, replaced_by|reason}}")
        for key in sorted(live - published):
            errors.append(f"{SETTINGS_SCHEMA}: {key} is not in {PUBLISHED_KEYS}; record it with CMUX_PUBLISHED_KEYS_WRITE=1")
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=None)
    parser.add_argument("--base", default=None)
    args = parser.parse_args(argv)
    root = args.root or Path(git(Path.cwd(), "rev-parse", "--show-toplevel").stdout.strip() or ".")
    base = args.base or os.environ.get("GITHUB_BASE_SHA") or None
    if base is None:
        parent = git(root, "rev-parse", "--verify", "-q", "HEAD^1")
        base = parent.stdout.strip() if parent.returncode == 0 else None

    prism_sock = ""
    prism_digest = None
    prism_meta = None
    prism_cache = None
    try:
        import persisted_formats_prism_cache as prism_cache  # noqa: PLC0415

        prism_sock = prism_cache.resolve_prism_socket()
        if prism_sock:
            prism_digest, prism_meta = prism_cache.compute_ac_key(
                root=root,
                base=base,
                script_paths=[Path(__file__).resolve()],
            )
            if prism_digest and prism_meta is not None:
                if prism_cache.ac_get_verdict(prism_sock, prism_digest, prism_meta) is not None:
                    print(f"persisted-formats: ok (base {base or 'none'})")
                    return 0
    except Exception:
        prism_sock = ""
        prism_digest = None
        prism_meta = None

    errors = check(root, base)
    for error in errors:
        print(f"persisted-formats: {error}", file=sys.stderr)
    if errors:
        print(f"persisted-formats: {len(errors)} problem(s); see {REGISTRY}'s and {APP_REGISTRY}'s headers",
              file=sys.stderr)
        return 1
    if prism_cache is not None and prism_sock and prism_digest and prism_meta is not None:
        try:
            prism_cache.ac_put_verdict(prism_sock, prism_digest, prism_meta)
        except Exception:
            pass
    print(f"persisted-formats: ok (base {base or 'none'})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
