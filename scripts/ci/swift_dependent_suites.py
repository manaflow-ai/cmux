#!/usr/bin/env python3
"""The Swift suites a pull request into feat-cmux-next runs: the changed suites, then the suites that use what changed.

cmux-next.yml's `cmux-next swift test (build fleet)` runs only the route's `swift_priority_filter` on such a pull
request (docs/ci/cmux-next-workflow-notes/2026-12-06-pr-swift-suites.md). Named only after the changed files
(`FooTests` for `Foo.swift`), it let a product change that broke a suite named otherwise merge green: cmux#77305
changed `UpdaterService`, and the UpdateClick suites, which reach it only through
`typealias Base = UpdateStagedYieldsToNewerTests`, went red first on the tip (12-08, with about 130 other tests). A
source with no suite of its name ran none, and a diff past the cap ran none. Leo, 2026-12-14: "we canT ALWAYS BE
ENCOUNTERING REDS IN THE FIRST PLACE".

cmux_next_route.py calls `shard` lazily: the routers only shrink (tests/test_ci_routers_ratchet.py, R6), and a
sparse checkout that lists the router's own imports but not this file keeps the changed suites alone. It reads
nothing from the router, so it adds no importer.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import os
import re
import subprocess
from pathlib import Path

PACKAGE = "Packages/macOS/CmuxNext/"
# The fleet step takes its env under 1024 bytes (2026-12-06-pr-swift-suites.md); the filter keeps to this.
MAX_FILTER_BYTES = 1000
# A top-level type a Swift file declares or extends: `public final class Name`, `@MainActor struct Name`,
# `extension Name`. Column 0 only, so a nested `struct Harness` names nothing on its own.
TOP_LEVEL_TYPE = re.compile(
    r"^(?:@[A-Za-z_][A-Za-z0-9_.]*(?:\([^)\n]*\))?\s+)*"
    r"(?:(?:public|package|internal|fileprivate|private|open|final|indirect|nonisolated|distributed)\s+)*"
    r"(class|struct|enum|actor|protocol|extension)\s+([A-Z][A-Za-z0-9_]*)", re.M)
# A member a changed Swift file declares one level in (`    func installClicked(`, `    static var shared`).
MEMBER = re.compile(
    r"^    (?:@[A-Za-z_][A-Za-z0-9_.]*(?:\([^)\n]*\))?\s+)*"
    r"(?:(?:public|package|internal|fileprivate|private|open|final|static|class|nonisolated|override|mutating|lazy"
    r"|weak|dynamic|convenience|required)\s+)*(?:func|var|let)\s+([a-zA-Z_][A-Za-z0-9_]*)", re.M)
# A member counts only when at most this many test files call it (`.installClicked`: 9 files; `.perform`: 509),
# and only with a name this long, so `send` or `card` ranks nothing.
RARE_MEMBER_FILES = 12
MIN_MEMBER_NAME = 5
SUITE_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
# Single-pass tokenizers equivalent to `\b(seed1|...)\b` (seeds/harness are `[A-Z][A-Za-z0-9_]*`) and
# `\.(member1|...)\b` (members are `[A-Za-z_][A-Za-z0-9_]*`): Unicode `\w` preserves exact `\b` boundaries.
_TYPE_TOKEN = re.compile(r"\b[A-Z]\w*")
_DOT_TOKEN = re.compile(r"\.([A-Za-z_]\w*)")


def top_level_types(text: str) -> tuple[set[str], set[str]]:
    """The top-level types a Swift source declares, and those it extends."""
    declared: set[str] = set()
    extended: set[str] = set()
    for kind, name in TOP_LEVEL_TYPE.findall(text):
        (extended if kind == "extension" else declared).add(name)
    return declared, extended - declared


def _swift_text(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return None


def package_declares(root: Path, names: set[str]) -> set[str]:
    """The `names` a CmuxNext source or test declares as a top-level type (one git grep). An extension of a
    system type (`extension NSView`) names no package type, and every suite would match it."""
    if not names:
        return set()
    pattern = (r"^(@[^ ]+ +)*((public|package|internal|fileprivate|private|open|final|indirect|nonisolated) +)*"
               r"(class|struct|enum|actor|protocol) +(" + "|".join(sorted(names)) + r")\b")
    try:
        found = subprocess.run(["git", "-C", str(root), "grep", "-h", "-o", "-E", pattern, "--", f"{PACKAGE}*.swift"],
                               capture_output=True, text=True, timeout=60, check=False)
    except (OSError, subprocess.SubprocessError):
        return set()
    return {match.group(1) for line in found.stdout.splitlines()
            if (match := re.search(r"([A-Z][A-Za-z0-9_]*)$", line.strip())) and match.group(1) in names}


def file_suites(path: Path, declared: set[str], isolated: frozenset[str]) -> set[str]:
    """The swift-testing or XCTest suites a test file holds: its top-level types named `...Tests`, else its stem."""
    suites = {name for name in declared if name.endswith("Tests")}
    if not suites and path.stem.endswith("Tests") and SUITE_NAME.fullmatch(path.stem):
        suites = {path.stem}
    return suites - isolated


def _scan_swift_files(directory: Path) -> list[Path]:
    found: list[Path] = []
    if not directory.is_dir():
        return found
    stack = [os.fspath(directory)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    if entry.is_dir(follow_symlinks=False):
                        stack.append(entry.path)
                    elif entry.name.endswith(".swift"):
                        found.append(Path(entry.path))
        except OSError:
            continue
    return found


def dependent_suites(root: Path, graph: dict, changed: list[str], tests: set[str],
                     isolated: frozenset[str] = frozenset()) -> list[str]:
    """The suites of the selected test targets that use what a changed CmuxNext Swift file declares, nearest first.

    `tests` are the test targets the route selects from the SwiftPM graph (the changed targets and every test
    target that depends on one). A test file is near when it calls a member the changed file declares that few test
    files call (`h.updater.installClicked()` in the UpdateClick suites, cmux#77305), or names a top-level type the
    changed file declares, or extends when the package declares it. Then, one hop, the suites that name a type one of
    those type users declares: a shared harness (`typealias Base = UpdateStagedYieldsToNewerTests`). A file the diff
    deletes names nothing here; the test-target compile sees what still uses it."""
    changed_paths = [root / name for name in changed if name.startswith(PACKAGE) and name.endswith(".swift")]
    if len(changed_paths) >= 4:
        with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 1, len(changed_paths))) as pool:
            changed_texts = list(pool.map(_swift_text, changed_paths))
    else:
        changed_texts = [_swift_text(p) for p in changed_paths]
    seeds: set[str] = set()
    extended: set[str] = set()
    members: set[str] = set()
    for source in changed_texts:
        if source is None:
            continue
        own, extends = top_level_types(source)
        seeds |= own
        extended |= extends
        members |= {member for member in MEMBER.findall(source) if len(member) >= MIN_MEMBER_NAME}

    def _collect_test_paths() -> list[Path]:
        all_paths: list[Path] = []
        for target in sorted(tests):
            entry = graph["targets"].get(target, {})
            if not entry.get("path") or entry.get("kind") != "test":
                continue
            all_paths.extend(sorted(_scan_swift_files(root / entry["path"])))
        return all_paths

    pending_ext = extended - seeds
    if pending_ext and not hasattr(subprocess.run, "call_args_list"):
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_decl = pool.submit(package_declares, root, pending_ext)
            f_paths = pool.submit(_collect_test_paths)
            seeds |= f_decl.result()
            if not seeds and not members:
                return []
            test_paths = f_paths.result()
    else:
        seeds |= package_declares(root, pending_ext)
        if not seeds and not members:
            return []
        test_paths = _collect_test_paths()

    has_seeds = bool(seeds)
    has_members = bool(members)

    def _parse_test_file(source: Path):
        body = _swift_text(source)
        if body is None:
            return None
        declared = top_level_types(body)[0]
        type_tokens = set(_TYPE_TOKEN.findall(body)) if has_seeds else set()
        called_members = (set(_DOT_TOKEN.findall(body)) & members) if has_members else set()
        return source, declared, type_tokens, called_members

    if len(test_paths) >= 4:
        with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 1, len(test_paths))) as pool:
            parsed = list(pool.map(_parse_test_file, test_paths))
    else:
        parsed = [_parse_test_file(p) for p in test_paths]

    files: list[tuple[Path, set[str], set[str], set[str]]] = []
    callers: dict[str, int] = {}
    for item in parsed:
        if item is None:
            continue
        _source, _declared, _type_tokens, called_members = item
        for member in called_members:
            callers[member] = callers.get(member, 0) + 1
        files.append(item)

    rare = {member for member, count in callers.items() if count <= RARE_MEMBER_FILES}
    direct: list[tuple[int, Path, set[str]]] = []
    harness: set[str] = set()
    for source, declared, type_tokens, called_members in files:
        types = ((type_tokens & seeds) - declared) if seeds else set()
        called = called_members & rare
        if types or called:
            direct.append((3 * len(called) + len(types), source, declared))
        if types:
            harness |= declared
    harness -= seeds
    near = {source for _, source, _ in direct}
    second: list[tuple[int, Path, set[str]]] = []
    if harness:
        for source, declared, type_tokens, _ in files:
            if source not in near and (hits := (type_tokens & harness) - declared):
                second.append((len(hits), source, declared))
    ordered: list[str] = []
    for _, source, declared in (sorted(direct, key=lambda row: (-row[0], str(row[1])))
                                + sorted(second, key=lambda row: (-row[0], str(row[1])))):
        for suite in sorted(file_suites(source, declared, isolated)):
            if suite not in ordered:
                ordered.append(suite)
    return ordered


def capped(first: list[str], then: list[str], cap: int) -> tuple[list[str], list[str]]:
    """`first` and then `then`, cut at `cap` names and MAX_FILTER_BYTES of `.*(A|B)\\.` filter."""
    kept: list[str] = []
    left: list[str] = []
    size = len(".*()\\.")
    for suite in first + then:
        if suite in kept or suite in left:
            continue
        cost = len(suite) + (1 if kept else 0)
        if len(kept) < cap and size + cost <= MAX_FILTER_BYTES:
            kept.append(suite)
            size += cost
        else:
            left.append(suite)
    return kept, left


def held_suites(root: Path, graph: dict, names: list[str], isolated: frozenset[str]) -> set[str]:
    """The suites `names` really stand for: a name taken from a test file is replaced by the suites whose compiled
    tests the file holds. `EmptyDockTabDropTests.swift` only extends WindowDockWindowTests, and one unknown name
    refuses the whole run (cmux#88644, 2026-12-25). A name with no file of its own stays."""
    try:
        import swift_static_suites as static  # noqa: PLC0415 - a sparse checkout may lack it: the names stay
    except ImportError:
        return set(names)
    wanted = set(names)

    def _find_matching() -> dict[str, list[Path]]:
        found_map: dict[str, list[Path]] = {}
        for target in graph["targets"].values():
            if target.get("kind") == "test" and target.get("path"):
                for source in _scan_swift_files(root / target["path"]):
                    if source.stem in wanted:
                        found_map.setdefault(source.stem, []).append(source)
        return found_map

    with ThreadPoolExecutor(max_workers=2) as pool:
        f_files = pool.submit(_find_matching)
        f_defines = pool.submit(static.package_defines, root / PACKAGE, "debug")
        files = f_files.result()
        defines = f_defines.result()
    suites: set[str] = set()
    for name in names:
        texts = [_swift_text(source) for source in files.get(name, [])]
        if not texts or None in texts:
            suites.add(name)
            continue
        held = set().union(*(static.scan(text, defines)[1] for text in texts))
        suites |= {name} if name in held else held - isolated
    return suites


def shard(root: Path, graph: dict, changed: list[str], result, cap: int, isolated: frozenset[str]) -> set[str]:
    """The route's priority shard: `result.priority_suites` (the changed suites) first, then the dependent suites
    of `result.tests`, within `cap` names and MAX_FILTER_BYTES. A wide diff keeps a capped shard rather than none,
    and `result.reasons` names what it leaves out."""
    own = sorted(result.priority_suites)
    dependents = dependent_suites(root, graph, changed, result.tests, isolated) \
        if result.tests and not result.all_tests else []
    kept, left = capped(own, dependents, cap)
    added = len(set(kept) - set(own))
    if added:
        result.reasons.append(f"{added} Swift suites use what this change declares (swift_dependent_suites.py)")
    if left:
        result.reasons.append(f"{len(left)} Swift suites left out of the priority shard (over {cap} names or"
                              f" {MAX_FILTER_BYTES} bytes, its filter stalls swift-testing): "
                              + ", ".join(left[:20]) + (" ..." if len(left) > 20 else ""))
    return held_suites(root, graph, kept, isolated)
