#!/usr/bin/env python3
"""Replay a changed file list on the base and current NEXT routers against the same checkout.

Reports wall seconds and GitTree blob reads, and exits nonzero if outputs or reasons differ.

    python3 scripts/measure/cmux-next-route.py --base HEAD^ [PATH ...]
    cmux-ci run --class light --measurement --ref SHA --script scripts/measure/cmux-next-route.py
"""

from __future__ import annotations

import argparse
import cProfile
import json
import sys
import time
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import cmux_next_route_replay as replay  # noqa: E402
import git_tree  # noqa: E402

WEB_CHANGE = ["webviews/src/agent-session/acpmux/direct.ts", "webviews/test/agent-pane-cached-chat-open.test.ts"]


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
    parser.add_argument("--base", default="HEAD^", help="git ref of the base router")
    parser.add_argument("--profile", action="store_true", help="also profile a fresh current router")
    parser.add_argument("paths", nargs="*", help="changed paths (default: a web view source and test)")
    args = parser.parse_args()
    paths = args.paths or WEB_CHANGE
    before, base_cost = measure(replay.load_router(ROOT, args.base), paths)
    after, current_cost = measure(replay.load_router(ROOT, None), paths)
    same = before == after
    result = {"base_ref": args.base, "paths": paths, "same": same, "base": base_cost, "current": current_cost}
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
