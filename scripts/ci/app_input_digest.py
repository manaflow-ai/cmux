#!/usr/bin/env python3
"""Print a stable digest of the inputs that can change the shipped NIGHTLY app bundle.

Computed from git objects only (`git ls-tree -r`, `git cat-file`): no checkout scan, no
GitHub API. Two commits with the same digest ship the same app inputs, so a build signed for
one is reusable for the other. This is a shadow measure: nothing consumes it to skip work yet.

Rule: a path is an input unless it is on the deny-list below. When unsure, keep it in (a
false "changed" only costs a build; a false "same" ships a stale app).

CI paths are the exception, kept narrow: `.github/` and `scripts/ci/` only count when
nightly.yml (transitively) names them, plus `scripts/ci/nightly-steps/` as a whole.

Usage:
  app_input_digest.py [--ref REV]            print the digest of REV (default HEAD)
  app_input_digest.py --replay N [--ref REV] over the last N first-parent commits, print
                                             commits, distinct digests, and the share whose
                                             digest equals its parent's ("no build needed");
                                             the newest commit's CI closure is applied to every commit
"""

from __future__ import annotations

import argparse
import bisect
from concurrent.futures import ThreadPoolExecutor
import functools
import os
import re
import subprocess
import sys
import threading

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import job_input_fingerprint as fingerprint  # noqa: E402
import result_key  # noqa: E402  (the one result key, cmuxterm-hq RFD 0217 part 2)

# v3: the digest is the one result key (scripts/ci/result_key.py) of step STEP over the input files (v2 hashed its own
# line format, with package tests and measure scripts out and what the product key lists in). A new version only
# misses: a build the old digest would have reused is built once more.
SCHEMA = "cmux-app-input-digest/v3"
STEP = "app-build"
WORKFLOW = ".github/workflows/nightly.yml"
ALWAYS_PREFIXES = ("scripts/ci/nightly-steps/", ".github/actions/")

# Trees that never reach the app bundle: documentation, tests-only trees, the website and
# workers, the iOS-only tree, agent tooling, and git hooks. Note cmux-tui/, webviews/,
# Packages/, ghostty*/ and cmux-next-ios/ are NOT here: the bundle embeds their builds.
DENY_PREFIXES = (
    "docs/", "design/", "plans/", "tests/", "tests_v2/", "web/", "workers/", "ios/",
    "homebrew-cmux/", "evals/", "experiments/", "agent-chat/", "scripts/git-hooks/",
    ".claude/", ".agents/", ".codex/", ".greptile/", ".lane-notes/", ".asc/",
    "capture-scratch/", "daemon/remote/",
)
DENY_FILES = frozenset({
    "CHANGELOG.md", "CLA.md", "CODE_OF_CONDUCT.md", "CONTRIBUTING.md", "SECURITY.md",
    "STYLE.md", "DESIGN.md", "CLAUDE.md", "AGENTS.md", "THIRD_PARTY_LICENSES.md",
    ".coderabbit.yaml", ".gitattributes", ".vercelignore", ".git-pr-body.md", ".gitkeep",
    "vercel.json",
})
DENY_NAMES = frozenset({"CLAUDE.md", "AGENTS.md"})
# Never bundled, the same as job_input_fingerprint.PRODUCT_EXCLUDES says for the nightly product key:
# a package's test targets (`xcodebuild build` of the app scheme compiles none) and the benchmark and
# measurement scripts no build phase runs. Measured 11-29..12-05: three of 184 nightly-next pushes
# changed only these and still changed this digest (tests/test_nightly_reuse_both_ways.py).
DENY_SCRIPT_PREFIXES = ("scripts/measure/", "scripts/fuzz/", "scripts/perf-bench/", "scripts/tests/",
                        "scripts/cmux-next/tests/")
PACKAGE_TESTS_RE = re.compile(r"^Packages/(?:[^/]+/){1,2}Tests/")
# Inside a denied tree, what the app bundles anyway: the Xcode project copies the model catalog
# snapshot from web/ (cmux.xcodeproj/project.pbxproj), so web/ is not wholly outside the app.
KEEP_PREFIXES = ("web/data/model-catalog/",)

REF_RE = re.compile(rb"(?:\.github|scripts)/[A-Za-z0-9_./-]+")
BARE_RE = re.compile(rb"[A-Za-z0-9_-]+\.(?:py|sh)")
# A CI script that imports a sibling (`sys.path.insert` then `import cmux_next_route`) names no file:
# the module name stands for scripts/ci/<name>.py.
IMPORT_RE = re.compile(rb"(?m)^[ \t]*(?:from|import)[ \t]+([A-Za-z_][A-Za-z0-9_]*)")


def git(*args: str, text: bool = True) -> str | bytes:
    out = subprocess.run(["git", *args], check=True, stdout=subprocess.PIPE).stdout
    return out.decode("utf-8", "replace") if text else out


def tree_entries(rev: str) -> dict[str, tuple[str, str, str]]:
    """path -> (mode, kind, oid) for every blob/gitlink in the commit."""
    raw = git("-c", "core.quotepath=off", "ls-tree", "-r", "-z", rev, text=False)
    entries = {}
    for rec in raw.split(b"\0"):
        if not rec:
            continue
        meta, path = rec.split(b"\t", 1)
        mode, kind, oid = meta.decode().split()
        entries[path.decode("utf-8", "replace")] = (mode, kind, oid)
    return entries


@functools.lru_cache(maxsize=None)  # a pure function of the path, asked ~85k times per commit over 200 commits
def deny_root(path: str) -> str | None:
    """The denied tree (or file) `path` sits in, or None when it is an input."""
    if path.startswith(KEEP_PREFIXES):
        return None
    for prefix in DENY_SCRIPT_PREFIXES:
        if path.startswith(prefix):
            return prefix.rstrip("/")
    tests = PACKAGE_TESTS_RE.match(path)
    if tests:
        return tests.group(0).rstrip("/")
    if path in DENY_FILES or path.rsplit("/", 1)[-1] in DENY_NAMES:
        return path
    for prefix in DENY_PREFIXES:
        if path.startswith(prefix):
            return prefix.rstrip("/")
    if path.startswith("README") and path.endswith(".md"):
        return path
    # Skill and release-note prose is not bundled except where it is named above.
    if path.startswith("skills/") and path.endswith(".md") and not path.startswith("skills/cmux-computer-use/"):
        return path
    return None


def denied(path: str) -> bool:
    return deny_root(path) is not None


def listed(path: str, keeps: set[str] | frozenset[str], root: str = "") -> bool:
    """True when the product key lists `path` or a directory holding it at or below `root`, the tree it
    would drop it from: `workers/cmux-vm/cli` keeps its files out of a denied `workers/`, while
    `Packages` never keeps `Packages/*/Tests` (the same rule as job_input_fingerprint.product_inputs)."""
    if not keeps:
        return False
    min_depth = root.count("/") + 1 if root else 1
    depth = 1
    idx = path.find("/")
    while idx >= 0:
        if depth >= min_depth and path[:idx] in keeps:
            return True
        depth += 1
        idx = path.find("/", idx + 1)
    return depth >= min_depth and path in keeps


def digest_reads(path: str, keeps: set[str], ci: set[str]) -> bool:
    """Whether the digest hashes `path`: CI files only when the nightly workflow reaches them, anything
    else unless denied, and always what the nightly product key lists."""
    if path.startswith((".github/", "scripts/ci/")):
        return path in ci or listed(path, keeps)
    root = deny_root(path)
    return root is None or listed(path, keeps, root)


_BATCH: subprocess.Popen | None = None
_BATCH_LOCK = threading.Lock()  # one cat-file process: digests of several commits may run at once


def read_blob(oid: str) -> bytes | None:
    """Blob bytes through one long-lived `git cat-file --batch` (None if missing or big)."""
    with _BATCH_LOCK:
        return _read_blob_locked(oid)


_DEFAULT_READ_BLOB = read_blob


def _read_blob_locked(oid: str) -> bytes | None:
    global _BATCH
    if _BATCH is None:
        _BATCH = subprocess.Popen(["git", "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True)
    try:
        _BATCH.stdin.write(oid.encode() + b"\n")
        _BATCH.stdin.flush()
        header = _BATCH.stdout.readline().split()
    except BrokenPipeError:
        header = []
    if len(header) < 3:
        _BATCH = None  # a missing object (partial clone) ends the batch process; start a new one next time
        return None
    size = int(header[2])
    data = _BATCH.stdout.read(size)
    _BATCH.stdout.read(1)
    return data if size <= 2_000_000 else None


def _parse_blob_refs(data: bytes | None) -> tuple[frozenset[str], frozenset[str]]:
    if data is None or b"\0" in data[:4096]:
        return frozenset(), frozenset()
    paths = frozenset(m.decode().rstrip(".") for m in REF_RE.findall(data))
    bare = frozenset(m.decode() for m in BARE_RE.findall(data))
    bare |= frozenset(m.decode() + ".py" for m in IMPORT_RE.findall(data))
    return paths, bare


_BLOB_REFS_CACHE: dict[str, tuple[frozenset[str], frozenset[str]]] = {}


def blob_refs(oid: str) -> tuple[frozenset[str], frozenset[str]]:
    """(paths named, bare script basenames named) by one blob; empty for big or binary blobs."""
    cached = _BLOB_REFS_CACHE.get(oid)
    if cached is not None:
        return cached
    res = _parse_blob_refs(read_blob(oid))
    _BLOB_REFS_CACHE[oid] = res
    return res


def _prefetch_blob_refs(oids: list[str]) -> None:
    """Pipeline uncached blob reads in bounded batches through the single `git cat-file --batch` process."""
    global _BATCH
    if read_blob is not _DEFAULT_READ_BLOB:
        return
    missing = list(dict.fromkeys(oid for oid in oids if oid not in _BLOB_REFS_CACHE))
    if len(missing) <= 1:
        return
    with _BATCH_LOCK:
        missing = [oid for oid in missing if oid not in _BLOB_REFS_CACHE]
        if not missing:
            return
        chunk_size = 64
        for start in range(0, len(missing), chunk_size):
            chunk = missing[start:start + chunk_size]
            if _BATCH is None:
                _BATCH = subprocess.Popen(
                    ["git", "cat-file", "--batch"],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True,
                )
            try:
                _BATCH.stdin.write(("".join(f"{oid}\n" for oid in chunk)).encode())
                _BATCH.stdin.flush()
            except BrokenPipeError:
                _BATCH = None
                for oid in chunk:
                    _BLOB_REFS_CACHE[oid] = _parse_blob_refs(_read_blob_locked(oid))
                continue
            for idx_in_chunk, oid in enumerate(chunk):
                header = _BATCH.stdout.readline().split()
                if len(header) < 3:
                    _BATCH = None
                    _BLOB_REFS_CACHE[oid] = (frozenset(), frozenset())
                    for rest_oid in chunk[idx_in_chunk + 1:]:
                        _BLOB_REFS_CACHE[rest_oid] = _parse_blob_refs(_read_blob_locked(rest_oid))
                    break
                size = int(header[2])
                data = _BATCH.stdout.read(size)
                _BATCH.stdout.read(1)
                _BLOB_REFS_CACHE[oid] = _parse_blob_refs(data if size <= 2_000_000 else None)


def ci_closure(entries: dict[str, tuple[str, str, str]]) -> set[str]:
    """CI-side files nightly.yml reaches: named paths, directory prefixes, sibling scripts."""
    ci_files = sorted(p for p in entries if p.startswith((".github/", "scripts/ci/")))
    by_base: dict[str, list[str]] = {}
    for p in ci_files:
        if p.startswith("scripts/ci/"):
            by_base.setdefault(p.rsplit("/", 1)[-1], []).append(p)
    included: set[str] = {p for p in ci_files if p.startswith(ALWAYS_PREFIXES)}
    if WORKFLOW in entries:
        included.add(WORKFLOW)
    frontier = list(included)
    scanned: set[str] = set()
    while frontier:
        batch_paths = [p for p in frontier if p not in scanned]
        frontier = []
        if not batch_paths:
            break
        batch_oids = []
        for path in batch_paths:
            scanned.add(path)
            entry = entries.get(path)
            if entry and entry[1] == "blob":
                batch_oids.append(entry[2])
        _prefetch_blob_refs(batch_oids)
        for path in batch_paths:
            entry = entries.get(path)
            if not entry or entry[1] != "blob":
                continue
            paths, bare = blob_refs(entry[2])
            found: set[str] = set()
            for ref in paths:
                if ref in entries:
                    found.add(ref)
                else:
                    pre = ref.rstrip("/") + "/"
                    at = bisect.bisect_left(ci_files, pre)
                    while at < len(ci_files) and ci_files[at].startswith(pre):
                        found.add(ci_files[at])
                        at += 1
            for name in bare:
                found.update(by_base.get(name, ()))
            for f in found:
                if f.startswith((".github/", "scripts/ci/")) and f not in included:
                    included.add(f)
                    frontier.append(f)
    return included


# A walk digests 60 neighbouring commits (app_pointer_publisher.py): their product keeps, CI closure and per-path
# decisions are each a function of a few blobs that rarely change between them, so each is computed once per
# distinct input and reused. Uncached, 20 commits took 57 s on a loaded fleet Mac, most of the shadow pointer's
# 5-minute step (cmux base red "NIGHTLY pointer (shadow)").
KEEP_SOURCES = (fingerprint.GRAPH, fingerprint.TUI_TREE_INPUTS, fingerprint.PROJECT)
_KEEPS: dict[tuple, frozenset[str]] = {}
_CLOSURES: dict[frozenset, frozenset[str]] = {}
_DECISIONS: dict[tuple, dict[str, bool]] = {}


def oid_of(entries: dict[str, tuple[str, str, str]], path: str) -> str | None:
    entry = entries.get(path)
    return entry[2] if entry else None


def keeps_for(rev: str, entries: dict[str, tuple[str, str, str]]) -> tuple[tuple, frozenset[str]]:
    """product_keeps reads only KEEP_SOURCES at rev (the crate graph, the cmux-tui tree inputs, the Xcode project)
    besides static lists, so commits whose three blobs match share one answer."""
    key = tuple(oid_of(entries, path) for path in KEEP_SOURCES)
    if key not in _KEEPS:
        _KEEPS[key] = frozenset(fingerprint.product_keeps(".", rev))
    return key, _KEEPS[key]


def closure_for(entries: dict[str, tuple[str, str, str]]) -> tuple[frozenset, frozenset[str]]:
    """ci_closure reads only the CI-side paths and blobs, so commits with the same CI files share one answer."""
    key = frozenset((p, e[2]) for p, e in entries.items() if p.startswith((".github/", "scripts/ci/")))
    if key not in _CLOSURES:
        _CLOSURES[key] = frozenset(ci_closure(entries))
    return key, _CLOSURES[key]


def digest_for(rev: str, fixed_ci: set[str] | None = None, *,
               entries: dict[str, tuple[str, str, str]] | None = None) -> str:
    """fixed_ci: replay passes the newest commit's CI closure, so an old commit's workflow and scripts need
    not be readable (a partial clone lacks old blobs); always-in prefixes are still taken from its own tree."""
    if entries is None:
        entries = tree_entries(rev)
    if fixed_ci is None:
        ci_key, ci = closure_for(entries)
    else:
        ci = frozenset(p for p in entries if p in fixed_ci or p.startswith(ALWAYS_PREFIXES))
        ci_key = ci
    # What the nightly product key lists stays in here too: the bundled cmux-tui tree's inputs reach into
    # workers/, plans/ and web/ (scripts/cmux-next/cmux-tui-tree-inputs.txt).
    keeps_key, keeps = keeps_for(rev, entries)
    decided = _DECISIONS.setdefault((keeps_key, ci_key), {})
    files = []
    for path, (mode, kind, oid) in entries.items():
        if kind not in ("blob", "commit"):
            continue
        reads = decided.get(path)
        if reads is None:
            reads = decided[path] = digest_reads(path, keeps, ci)
        if not reads:
            continue
        files.append([path, mode, oid])  # a gitlink's mode (160000) says it is a commit
    return result_key.result_key(STEP, sorted(files), version=SCHEMA)


def replay(ref: str, n: int) -> int:
    # n+1 so the oldest counted commit has a parent to compare with.
    revs = git("rev-list", "--first-parent", f"--max-count={n + 1}", ref).split()
    if len(revs) > 2:
        workers = min(8, os.cpu_count() or 4, len(revs))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            all_entries = list(pool.map(tree_entries, revs))
    else:
        all_entries = [tree_entries(r) for r in revs]
    ci = ci_closure(all_entries[0])
    digests = [digest_for(r, ci, entries=ent) for r, ent in zip(revs, all_entries)]
    commits = len(revs) - 1 if len(revs) > 1 else len(revs)
    same = sum(1 for i in range(commits) if i + 1 < len(revs) and digests[i] == digests[i + 1])
    print(f"ref: {ref}")
    print(f"commits: {commits}")
    print(f"distinct_digests: {len(set(digests[:commits]))}")
    print(f"same_as_parent: {same}")
    print(f"no_build_needed_rate: {same / commits:.4f}" if commits else "no_build_needed_rate: n/a")
    return 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--ref", default="HEAD")
    ap.add_argument("--replay", type=int, metavar="N")
    args = ap.parse_args(argv)
    if args.replay:
        return replay(args.ref, args.replay)
    print(digest_for(args.ref))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
