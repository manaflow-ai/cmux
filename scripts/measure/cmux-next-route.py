#!/usr/bin/env python3
"""Replay the base and current NEXT routing and placement code against one checkout.

Both use this checkout's inputs and graph reader. Reports wall seconds and GitTree blob reads,
and exits nonzero if outputs or reasons differ.

    python3 scripts/measure/cmux-next-route.py --base BASE [PATH ...]
"""

from __future__ import annotations

import argparse
import cProfile
import json
import subprocess
import sys
import time
from pathlib import Path
from types import ModuleType
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import cmux_next_route_replay as replay  # noqa: E402
import git_tree  # noqa: E402

WEB_CHANGE = ["webviews/src/agent-session/acpmux/direct.ts", "webviews/test/agent-pane-cached-chat-open.test.ts"]


def measure_base(ref: str, paths: list[str]):
    # The replay loader pins the router and Swift selector. The daemon router imports placement lazily.
    path = ROOT / "scripts/ci/affected_jobs.py"
    source = subprocess.check_output(["git", "show", f"{ref}:{path.relative_to(ROOT)}"], cwd=ROOT)
    placement = ModuleType("affected_jobs")
    placement.__file__ = str(path)
    with mock.patch.dict(sys.modules, affected_jobs=placement):
        exec(compile(source, placement.__file__, "exec"), vars(placement))
        return measure(replay.load_router(ROOT, ref), paths)


def measure(router: replay.Router, paths: list[str]):
    reads = 0
    read_blob = git_tree.GitTree._blob

    def counted(tree: git_tree.GitTree, path: str, oid: str) -> bytes:
        nonlocal reads
        reads += 1
        return read_blob(tree, path, oid)

    with mock.patch.object(git_tree.GitTree, "_blob", counted):
        start = time.perf_counter()
        result = router(paths)
        elapsed = time.perf_counter() - start
    return result, {"seconds": round(elapsed, 3), "blob_reads": reads}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", required=True, help="git ref of the base router")
    parser.add_argument("--profile", action="store_true", help="also profile a fresh current router")
    parser.add_argument("paths", nargs="*", help="changed paths (default: a web view source and test)")
    args = parser.parse_args()
    paths = args.paths or WEB_CHANGE
    base_ref = subprocess.check_output(["git", "rev-parse", "--verify", f"{args.base}^{{commit}}"],
                                       cwd=ROOT, text=True).strip()
    before, base_cost = measure_base(base_ref, paths)
    after, current_cost = measure(replay.load_router(ROOT, None), paths)
    same = before == after
    result = {"base_ref": base_ref, "paths": paths, "same": same, "base": base_cost, "current": current_cost}
    if not same:
        result.update(before=before, after=after)
    print(json.dumps(result))
    if args.profile:
        profile = cProfile.Profile()
        profile.runcall(replay.load_router(ROOT, None), paths)
        profile.print_stats(sort="cumulative")
    return 0 if same else 1


if __name__ == "__main__":
    sys.exit(main())
