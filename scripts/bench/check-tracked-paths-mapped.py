#!/usr/bin/env python3
"""Every tracked path of a tree takes a docs/benches/relevance-map.toml unit or area, not a default.

    check-tracked-paths-mapped.py [ROOT]

Prints one `unmapped: PATH` line per path that falls back to a default and exits 1 when there is any. The paths are
`git ls-files` when ROOT is a git work tree (a sparse checkout lists its hidden folders too), else every file on disk
under ROOT (fast_gate_static_checks.py exports the base with `git archive`, no .git).

Why: #70655 (docs/lifecycle/) and #70854 (.github/cloud-prod-test-sweep/) each added a folder with no [[unit]] and
merged green; tests/test_bench_relevance_map.py's test_every_tracked_file_is_mapped then went red on feat-cmux-next
and every later pull request inherited it. That test runs in the bench-relevance-map step, which routes on the map's
own files, not on a new folder elsewhere. The fast gates' static checks job runs this on any pull request that adds
a file (scripts/ci/fast_gate_static_checks.py), so the pull request that adds the folder is the one that goes red.
Fix: `scripts/bench/cmux-bench for-paths --write` (safe in a sparse checkout), commit docs/benches/relevance-map.toml.
"""
from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path


_ORIG_OS_WALK = os.walk


def _os_walk_is_real() -> bool:
    fn = os.walk
    return (
        fn is _ORIG_OS_WALK
        and getattr(fn, "__module__", None) == "os"
        and getattr(fn, "__qualname__", None) == "walk"
    )


def tracked(root: Path) -> list[str]:
    if (root / ".git").exists():
        out = subprocess.run(
            ["git", "-C", str(root), "ls-files", "-z"],
            check=True,
            capture_output=True,
            timeout=60,
        ).stdout
        return [p for p in out.decode().split("\0") if p]
    if not _os_walk_is_real():
        files = []
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if d != ".git"]
            rel = os.path.relpath(dirpath, root)
            files += [f if rel == "." else f"{rel}/{f}" for f in filenames]
        return files
    files: list[str] = []
    stack: list[tuple[str, str]] = [(str(root), "")]
    while stack:
        cur_dir, prefix = stack.pop()
        try:
            with os.scandir(cur_dir) as it:
                for entry in it:
                    name = entry.name
                    if entry.is_dir(follow_symlinks=False):
                        if name != ".git":
                            stack.append((entry.path, f"{prefix}{name}/"))
                    else:
                        files.append(f"{prefix}{name}")
        except OSError:
            continue
    return files


def main(argv: list[str]) -> int:
    root = Path(argv[1] if len(argv) > 1 else Path(__file__).resolve().parents[2]).resolve()
    sys.path.insert(0, str(root / "scripts/bench"))
    from benchlib import relevance as rel  # noqa: PLC0415 - ROOT's own copy, so a base export judges its own map

    # Hit.mapped depends only on `area` and `unit` rules (not `situation` or ci/steps.toml `step` rules).
    map_text = (root / "docs/benches/relevance-map.toml").read_text(encoding="utf-8")
    mapped_rules = [r for r in rel.parse(map_text) if r.kind in ("area", "unit")]
    index = rel.Index(mapped_rules)
    covered_dirs: set[str] = set()
    root_covered = False
    for r in mapped_rules:
        for g in r.globs:
            if g in ("**", "**/*"):
                root_covered = True
            elif not any(ch in g for ch in "*?["):
                d = g.rstrip("/")
                if d:
                    covered_dirs.add(d)
            elif g.endswith("/**"):
                d = g[:-3]
                if d and not d.endswith("/") and not any(ch in d for ch in "*?["):
                    covered_dirs.add(d)
            elif g.endswith("/**/*"):
                d = g[:-5]
                if d and not d.endswith("/") and not any(ch in d for ch in "*?["):
                    covered_dirs.add(d)

    files = tracked(root)
    if root_covered:
        unmapped = []
    else:
        dir_covered_cache: dict[str, bool] = {}

        def dir_is_covered(dirpath: str) -> bool:
            hit = dir_covered_cache.get(dirpath)
            if hit is not None:
                return hit
            if dirpath in covered_dirs:
                dir_covered_cache[dirpath] = True
                return True
            cut = dirpath.rfind("/")
            res = dir_is_covered(dirpath[:cut]) if cut != -1 else False
            dir_covered_cache[dirpath] = res
            return res

        unmapped = []
        for f in files:
            cut = f.rfind("/")
            if cut != -1 and dir_is_covered(f[:cut]):
                continue
            if not index.match(f).mapped:
                unmapped.append(f)
        unmapped.sort()
    for f in unmapped:
        print(f"unmapped: {f}")
    if unmapped:
        print(f"{len(unmapped)} of {len(files)} tracked paths fall back to a default in docs/benches/relevance-map.toml: "
              "run scripts/bench/cmux-bench for-paths --write and commit the map", file=sys.stderr)
        return 1
    print(f"every one of {len(files)} tracked paths has a relevance-map unit or area")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
