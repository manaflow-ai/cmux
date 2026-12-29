#!/usr/bin/env python3
"""Key each Swift package's test inputs, so a pull request run can reuse an earlier pass.

A package's key hashes the git blobs (and gitlink revisions) at a commit of
everything select_package_tests.py says can change its tests: the package and
its path dependencies, their extra inputs, and the job's global inputs. Paths
the selector does not know to be unrelated go into every key too, since the
selector picks every package for them. `--extra name=value` adds what is not in
the tree, such as the Xcode the job tests with.

Reading the commit rather than the working tree keeps build products and
uncommitted edits out of the key.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # this script's siblings, under `python3 -I` too
from select_package_tests import GLOBAL_INPUTS, UNRELATED_PREFIXES, UNRELATED_SUFFIXES, dependency_reader, input_globs, input_prefixes, matches_glob, package_dirs

VERSION = 1


def tree_entries(root: Path, revision: str) -> dict[str, str]:
    """Path -> blob or gitlink id for every entry of `revision`'s tree."""
    output = subprocess.run(
        ["git", "-C", str(root), "ls-tree", "-r", "-z", "--full-tree", revision],
        check=True, capture_output=True, text=True,
    ).stdout
    entries = {}
    for record in output.split("\0"):
        if record:
            meta, _, path = record.partition("\t")
            entries[path] = meta.split()[2]
    return entries


def digest(*parts: object) -> str:
    return hashlib.sha256(json.dumps(parts, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def package_keys(root: Path, packages: list[str], extras: list[str], revision: str = "HEAD") -> dict[str, str]:
    dirs = package_dirs(root)
    missing = [name for name in packages if name not in dirs]
    if missing:
        raise SystemExit(f"package not found under Packages/*/: {', '.join(missing)}")
    with ThreadPoolExecutor(max_workers=1) as pool:
        entries_fut = pool.submit(tree_entries, root, revision)
        dependencies = dependency_reader(root)
        # All packages classify known paths, including packages outside this selection.
        owners: dict[str, list[str]] = {}
        glob_owners: dict[str, list[str]] = {}
        selected = set(packages)
        for name in dirs:
            for prefix in input_prefixes(root, name, dirs, dependencies=dependencies):
                bucket = owners.setdefault(prefix.rstrip("/"), [])
                if name in selected:
                    bucket.append(name)
            for pattern in input_globs(root, name, dirs, dependencies=dependencies):
                bucket = glob_owners.setdefault(pattern, [])
                if name in selected:
                    bucket.append(name)
        # Pre-split static prefix before the first wildcard so non-matching paths
        # skip fnmatch in O(1).
        glob_checks = [
            (pattern.split("*", 1)[0].split("?", 1)[0].split("[", 1)[0], pattern, bucket)
            for pattern, bucket in glob_owners.items()
        ]

        global_paths = {path.rstrip("/") for path in GLOBAL_INPUTS}
        # Fast-skip UNRELATED_PREFIXES whose top-level directory cannot match any
        # owner prefix, global input, or glob pattern (skips ~70k+ unrelated files
        # in one C-level str.startswith check).
        if (
            "" not in owners
            and "" not in global_paths
            and all("/" in static_prefix for static_prefix, _, _ in glob_checks)
        ):
            guarded_roots = (
                {p.split("/", 1)[0] for p in owners}
                | {p.split("/", 1)[0] for p in global_paths}
                | {sp.split("/", 1)[0] for sp, _, _ in glob_checks}
            )
            fast_skip = tuple(
                pref
                for pref in UNRELATED_PREFIXES
                if pref.endswith("/") and pref.split("/", 1)[0] not in guarded_roots
            )
        else:
            fast_skip = ()
        entries = entries_fut.result()

    # Cache parent-directory ancestor classifications so sibling files in the
    # same directory do not re-walk rpartition("/") chains.
    dir_cache: dict[str, tuple[bool, bool, tuple[str, ...]]] = {"": (False, False, ())}

    def _classify_dir(directory: str) -> tuple[bool, bool, tuple[str, ...]]:
        cached = dir_cache.get(directory)
        if cached is not None:
            return cached
        parent = directory.rpartition("/")[0]
        p_known, p_common, p_targets = _classify_dir(parent)
        d_known = p_known
        d_common = p_common
        own = owners.get(directory)
        if own is not None:
            d_known = True
            if own:
                d_targets = tuple(dict.fromkeys((*p_targets, *own)))
            else:
                d_targets = p_targets
        else:
            d_targets = p_targets
        if directory in global_paths:
            d_common = True
        res = (d_known, d_common, d_targets)
        dir_cache[directory] = res
        return res

    inputs: dict[str, list[tuple[str, str]]] = {name: [] for name in packages}
    shared = []
    for path in sorted(entries):
        if fast_skip and path.startswith(fast_skip):
            continue
        # Include the path itself for gitlinks. Nested dependencies can reach
        # the same file more than once, but the original union hashed it once.
        row = (path, entries[path])
        parent = path.rpartition("/")[0]
        known, common, parent_targets = _classify_dir(parent)
        exact_own = owners.get(path)
        targets: set[str] | tuple[str, ...]
        if exact_own is not None:
            known = True
            targets = set(parent_targets)
            targets.update(exact_own)
        else:
            targets = parent_targets
        if path in global_paths:
            common = True
        for static_prefix, pattern, bucket in glob_checks:
            if path.startswith(static_prefix) and matches_glob(path, pattern):
                known = True
                if not isinstance(targets, set):
                    targets = set(targets)
                targets.update(bucket)
        for name in targets:
            inputs[name].append(row)
        if common or not (known or path.startswith("Packages/")
                          or path.startswith(UNRELATED_PREFIXES) or path.endswith(UNRELATED_SUFFIXES)):
            shared.append(row)
    shared_key = digest(VERSION, sorted(extras), shared)
    return {name: digest(shared_key, name, inputs[name]) for name in packages}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--packages-file", type=Path, required=True)
    parser.add_argument("--extra", action="append", default=[], help="name=value outside the tree")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args(argv)
    packages = [line for line in args.packages_file.read_text(encoding="utf-8").splitlines() if line]
    keys = package_keys(args.root.resolve(), list(dict.fromkeys(packages)), args.extra)
    args.output.write_text(json.dumps(keys, sort_keys=True) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
