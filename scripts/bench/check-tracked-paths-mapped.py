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


def tracked(root: Path) -> list[str]:
    if (root / ".git").exists():
        out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], check=True, capture_output=True).stdout
        return [p for p in out.decode().split("\0") if p]
    files = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d != ".git"]
        rel = os.path.relpath(dirpath, root)
        files += [f if rel == "." else f"{rel}/{f}" for f in filenames]
    return files


def main(argv: list[str]) -> int:
    root = Path(argv[1] if len(argv) > 1 else Path(__file__).resolve().parents[2]).resolve()
    sys.path.insert(0, str(root / "scripts/bench"))
    from benchlib import relevance as rel  # noqa: PLC0415 - ROOT's own copy, so a base export judges its own map

    index = rel.load(root / "docs/benches/relevance-map.toml", root / "ci/steps.toml")
    files = tracked(root)
    unmapped = sorted(f for f in files if not index.match(f).mapped)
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
