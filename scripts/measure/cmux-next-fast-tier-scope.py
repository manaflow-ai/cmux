#!/usr/bin/env python3
"""Compare Swift fast-tier suite lookup costs using the same graph and source tree.

Checks both routing entry points for identical selections and reasons. Times
suite lookup separately from the wider route and counts Swift directory walks
and file reads across the registered suites.

Run: cmux-ci run --os linux --class light --measurement --script scripts/measure/cmux-next-fast-tier-scope.py --ref HEAD_SHA --arg=--base --arg=BASE_SHA
"""

import argparse
import json
from pathlib import Path
from statistics import median
import subprocess
import sys
from time import perf_counter
from types import ModuleType
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))

ROUTER = "scripts/ci/cmux_next_route.py"
RUNNER = "scripts/cmux-next/fast-tier.py"
CASES = (
    (["Packages/macOS/CmuxNext/Sources/CmuxNextApp/AppActions+Workspaces.swift"], set()),
    (["cmux-tui/spec/sdk-schema.json"], set()),
    (["schemas/settings/settings-schema.json"], set()),
    (["scripts/cmux-next/fast-tier.json"], set()),
    (["Packages/macOS/CmuxNext/Package.swift"], {"full-ci"}),
)


def load(path, revision):
    module = ModuleType(Path(path).stem)
    module.__file__ = str(ROOT / path)
    content = (subprocess.check_output(["git", "show", f"{revision}:{path}"], cwd=ROOT)
               if revision else (ROOT / path).read_bytes())
    with mock.patch.dict(sys.modules, {module.__name__: module}):
        exec(compile(content, module.__file__, "exec"), vars(module))
    return module


def measure(router, runner, samples):
    graph = router.load_graph(ROOT)
    entries = [entry for entry in runner.load_entries(ROOT / router.FAST_TIER_REGISTRY)
               if entry["kind"] == "swift"]
    routes = [router.route(ROOT, "pull_request", paths, labels) for paths, labels in CASES]
    walks = reads = 0
    walk, read = Path.rglob, Path.read_text

    def counted_walk(path, pattern):
        nonlocal walks
        walks += 1
        return walk(path, pattern)

    def counted_read(path, *args, **kwargs):
        nonlocal reads
        reads += path.suffix == ".swift"
        return read(path, *args, **kwargs)

    elapsed = []
    with mock.patch.dict(sys.modules, cmux_next_route=router), \
         mock.patch.object(Path, "rglob", counted_walk), \
         mock.patch.object(Path, "read_text", counted_read), \
         mock.patch.object(router, "route") as route:
        for _ in range(samples):
            walks = reads = 0
            start = perf_counter()
            router_scope = router._fast_tier_scope(ROOT, graph)
            runner_scopes = []
            for (paths, labels), result in zip(CASES, routes):
                route.return_value = result
                runner_scopes.append(runner.swift_scope(ROOT, entries, paths, labels))
            elapsed.append(perf_counter() - start)

    verdict = [vars(result) for result in routes], vars(router_scope), runner_scopes
    return verdict, {"median_ms": round(median(elapsed) * 1000, 2), "walks": walks, "swift_reads": reads}


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", required=True, help="git revision of the earlier router and runner")
    parser.add_argument("--samples", type=int, default=12)
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("--samples must be positive")

    base = subprocess.check_output(["git", "rev-parse", "--verify", f"{args.base}^{{commit}}"],
                                   cwd=ROOT, text=True).strip()
    before, base_cost = measure(load(ROUTER, base), load(RUNNER, base), args.samples)
    after, current_cost = measure(load(ROUTER, None), load(RUNNER, None), args.samples)
    same = before == after
    print(json.dumps({"base": base, "samples": args.samples, "same": same, "before": base_cost,
                      "after": current_cost}, indent=2))
    return 0 if same else 1


if __name__ == "__main__":
    sys.exit(main())
