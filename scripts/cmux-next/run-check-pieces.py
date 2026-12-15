#!/usr/bin/env python3
"""Run every piece of a package script with Critical-Path Method (CPM) DAG scheduling.

`bun run check` in webviews was one `&&` chain: a red text-focus guard (AddDeviceView.swift, 2026-10-22)
stopped it before fmt, lint and the type check, so a local run, the web-bundles dispatch and iroh-v2
never reported those. The chain now lives in `check:pieces`, which CI (ci-web.yml) and the pre-push
lint (scripts/web_lint_prepush.py check_pieces) already run piece by piece; `check` runs this.

Each piece is classified as either a sequential barrier (code generators or commands that may mutate
workspace files, e.g. `protocol:codegen`) or an independent read-only check (`check:*`, `vp fmt --check`,
`vp lint`, `vp check`, etc.). Barriers induce explicit precedence edges (every earlier check finishes
before a barrier; a barrier finishes before every subsequent check), forming a DAG.

The scheduler validates acyclicity with Kahn's topological sort, computes exact Critical-Path Method
(CPM) earliest/latest start and finish times, total slack, and bottom-level path lengths:

    ES(u) = max_{p in pred(u)} EF(p),      EF(u) = ES(u) + d(u)
    LF(u) = min_{s in succ(u)} LS(s),      LS(u) = LF(u) - d(u)
    b(u)  = d(u) + max_{s in succ(u)} b(s), slack(u) = LS(u) - ES(u)

Ready nodes are dispatched in descending bottom-level order (zero-slack critical path first) across a
bounded worker pool so long-pole checks start immediately after their prerequisites instead of straggling
behind fast checks.

  python3 ../scripts/cmux-next/run-check-pieces.py [SCRIPT] [-j N] [--plan] [--json] [--timings FILE]

Prints each piece's output under a header without interleaving, then one line per red piece in
declaration order on stderr. Exits 1 when any piece failed.
"""
from __future__ import annotations

import argparse
import collections
import concurrent.futures
import dataclasses
import heapq
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

# Empirically measured default duration priors (seconds) for webviews check:pieces so cold runs
# launch long-pole checks first without needing a prior timings file.
DEFAULT_PRIORS_S: dict[str, float] = {
    "bun run check:stable-ref-reads": 107.4,
    "bun run check:compiler-bails": 61.4,
    "vp lint": 25.5,
    "vp check --no-fmt --no-lint": 18.6,
    "bun run check:closed-kit": 17.8,
    "bun run check:ui-review": 15.1,
    "vp fmt --check": 12.5,
    "bun run check:design-tokens": 12.1,
    "bun run check:attachment-caps": 8.4,
    "bun run check:effect-cleanup": 7.1,
    "bun run check:pane-selectors": 5.2,
    "bun run check:switch-fetches": 5.0,
    "bun run check:system-blue": 4.5,
    "bun run check:browser-lanes": 3.9,
    "bun run check:catalog-unused": 3.4,
    "bun run check:fixed-waits": 3.4,
    "bun run check:text-focus": 2.7,
    "bun run check:component-manifest": 2.6,
    "bun run check:layers": 1.7,
    "bun run check:type-scale": 1.4,
    "bun run check:whole-list-rows": 1.4,
    "bun run check:surface-bypass": 1.3,
    "bun run check:duplicate-bindings": 1.2,
    "bun run check:dialog-keys": 1.2,
    "bun run check:unbounded-list-maps": 1.1,
    "bun run check:catalog-keys": 1.0,
    "bun run protocol:codegen": 0.1,
}

# Patterns that disqualify a command from being treated as read-only / safe to parallelize.
MUTATING_RE = re.compile(
    r"(?:^|\s)(?:--fix|--write|-w\b|install\b|codegen\b)|>>?\s*\S"
)
READONLY_DIRECT_RE = re.compile(
    r"^(?:vp\s+(?:fmt\s+--check|lint\b|check\b)|oxlint\b|tsc\b.*--noEmit|tsgo\b.*--noEmit)"
)
BUN_CHECK_RE = re.compile(r"^bun\s+run\s+(check(?::[A-Za-z0-9._-]+)?)$")


@dataclasses.dataclass(frozen=True)
class CPMNode:
    index: int
    piece: str
    barrier: bool
    duration: float
    es: float
    ef: float
    ls: float
    lf: float
    slack: float
    bottom_level: float
    critical: bool
    preds: tuple[int, ...]
    succs: tuple[int, ...]


def read_scripts(package: Path) -> dict[str, str]:
    data = json.loads((package / "package.json").read_text(encoding="utf-8"))
    scripts = data.get("scripts", {})
    return scripts if isinstance(scripts, dict) else {}


def pieces(package: Path, script: str) -> list[str]:
    body = read_scripts(package).get(script)
    if not body:
        raise SystemExit(f"run-check-pieces: {package / 'package.json'} has no {script!r} script")
    return [piece.strip() for piece in body.split("&&") if piece.strip()]


def is_readonly_piece(piece: str, scripts: dict[str, str]) -> bool:
    """True iff PIECE is a verified read-only check that can safely run concurrently with siblings."""
    if MUTATING_RE.search(piece):
        return False
    m = BUN_CHECK_RE.match(piece)
    if m:
        body = scripts.get(m.group(1), "")
        if not body or MUTATING_RE.search(body):
            return False
        # Every `gen-*` invocation inside a check script must carry `--check`.
        for segment in body.split("&&"):
            seg = segment.strip()
            if re.search(r"\bgen[-_]", seg) and "--check" not in seg:
                return False
        return True
    return bool(READONLY_DIRECT_RE.match(piece))


def estimate_duration(piece: str, timings: dict[str, float] | None = None) -> float:
    """Return duration weight in seconds for CPM priority ordering."""
    if timings and piece in timings and timings[piece] >= 0:
        return float(timings[piece])
    if piece in DEFAULT_PRIORS_S:
        return DEFAULT_PRIORS_S[piece]
    if piece.startswith("vp check"):
        return 18.0
    if piece.startswith("vp lint"):
        return 20.0
    if piece.startswith("vp fmt"):
        return 10.0
    if piece.startswith("bun run check:"):
        return 2.0
    return 1.0


def build_dag(piece_list: list[str], scripts: dict[str, str]) -> tuple[list[bool], list[tuple[int, int]]]:
    """Construct precedence edges from barrier/read-only classification.

    Any barrier piece waits for all checks in the preceding wave, and every check in the
    following wave waits for that barrier. Adjacent barriers are chained sequentially.
    """
    barriers = [not is_readonly_piece(p, scripts) for p in piece_list]
    edges: list[tuple[int, int]] = []
    last_barrier: int | None = None
    wave: list[int] = []

    for i, is_barrier in enumerate(barriers):
        if is_barrier:
            if wave:
                for w in wave:
                    edges.append((w, i))
                wave = []
            elif last_barrier is not None:
                edges.append((last_barrier, i))
            last_barrier = i
        else:
            if last_barrier is not None:
                edges.append((last_barrier, i))
            wave.append(i)
    return barriers, edges


def compute_cpm(
    piece_list: list[str],
    barriers: list[bool],
    edges: list[tuple[int, int]],
    durations: list[float],
) -> tuple[list[CPMNode], float, list[int]]:
    """Compute exact CPM schedule via Kahn's topological sort + forward/backward passes.

    Returns (nodes_by_index, makespan_lower_bound, critical_path_indices).
    Raises ValueError if the DAG contains a cycle.
    """
    n = len(piece_list)
    preds: list[list[int]] = [[] for _ in range(n)]
    succs: list[list[int]] = [[] for _ in range(n)]
    indeg = [0] * n
    for u, v in edges:
        if u == v:
            raise ValueError(f"dependency cycle detected on node {u} ({piece_list[u]})")
        succs[u].append(v)
        preds[v].append(u)
        indeg[v] += 1

    # Kahn's topological sort (O(|V| + |E|))
    q = collections.deque(i for i in range(n) if indeg[i] == 0)
    topo: list[int] = []
    while q:
        u = q.popleft()
        topo.append(u)
        for v in succs[u]:
            indeg[v] -= 1
            if indeg[v] == 0:
                q.append(v)
    if len(topo) != n:
        raise ValueError("dependency cycle detected in check-pieces DAG")

    # Forward pass: Earliest Start (ES) and Earliest Finish (EF)
    es = [0.0] * n
    ef = [0.0] * n
    for u in topo:
        es[u] = max((ef[p] for p in preds[u]), default=0.0)
        ef[u] = es[u] + max(0.0, durations[u])
    makespan = max(ef, default=0.0)

    # Backward pass: Latest Finish (LF), Latest Start (LS), Bottom-Level b(u), Total Slack
    lf = [makespan] * n
    ls = [0.0] * n
    bottom = [0.0] * n
    for u in reversed(topo):
        if succs[u]:
            lf[u] = min(ls[s] for s in succs[u])
            bottom[u] = max(0.0, durations[u]) + max(bottom[s] for s in succs[u])
        else:
            lf[u] = makespan
            bottom[u] = max(0.0, durations[u])
        ls[u] = lf[u] - max(0.0, durations[u])

    eps = 1e-9
    nodes = [
        CPMNode(
            index=i,
            piece=piece_list[i],
            barrier=barriers[i],
            duration=round(durations[i], 3),
            es=round(es[i], 3),
            ef=round(ef[i], 3),
            ls=round(ls[i], 3),
            lf=round(lf[i], 3),
            slack=round(max(0.0, ls[i] - es[i]), 3),
            bottom_level=round(bottom[i], 3),
            critical=(ls[i] - es[i]) <= eps,
            preds=tuple(sorted(preds[i])),
            succs=tuple(sorted(succs[i])),
        )
        for i in range(n)
    ]
    critical_path = [u for u in topo if nodes[u].critical]
    return nodes, round(makespan, 3), critical_path


def simulate_makespan(nodes: list[CPMNode], jobs: int, *, use_cpm_priority: bool = True) -> float:
    """Discrete-event simulation of DAG list scheduling on `jobs` workers."""
    n = len(nodes)
    if n == 0:
        return 0.0
    jobs = max(1, jobs)
    rem_preds = [len(node.preds) for node in nodes]
    ready: list[tuple] = []

    def push_ready(idx: int) -> None:
        node = nodes[idx]
        if use_cpm_priority:
            key = (-node.bottom_level, node.slack, -node.duration, idx)
        else:
            key = (idx,)
        heapq.heappush(ready, (key, idx))

    for i in range(n):
        if rem_preds[i] == 0:
            push_ready(i)

    # Min-heap of running tasks: (finish_time, idx)
    running: list[tuple[float, int]] = []
    now = 0.0
    finished = 0
    while finished < n:
        while ready and len(running) < jobs:
            _, idx = heapq.heappop(ready)
            heapq.heappush(running, (now + nodes[idx].duration, idx))
        if not running:
            break
        now, done_idx = heapq.heappop(running)
        finished += 1
        for s in nodes[done_idx].succs:
            rem_preds[s] -= 1
            if rem_preds[s] == 0:
                push_ready(s)
    return round(now, 3)


def load_timings(path: Path | None) -> dict[str, float]:
    if path is None or not path.is_file():
        return {}
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(raw, dict):
        return {}
    return {k: float(v) for k, v in raw.items() if isinstance(k, str) and isinstance(v, (int, float)) and v >= 0}


def save_timings(path: Path, observed: dict[str, float]) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(path.suffix + ".tmp")
        tmp.write_text(json.dumps({k: round(v, 3) for k, v in sorted(observed.items())}, indent=2) + "\n",
                       encoding="utf-8")
        os.replace(tmp, path)
    except OSError as exc:
        print(f"run-check-pieces: could not write {path}: {exc}", file=sys.stderr)


def _run_piece(piece: str, package: Path, env: dict[str, str]) -> tuple[int, float, str]:
    t0 = time.monotonic()
    with tempfile.TemporaryFile(mode="w+b") as buf:
        proc = subprocess.run(
            piece,
            shell=True,
            cwd=package,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=buf,
            stderr=subprocess.STDOUT,
        )
        elapsed = time.monotonic() - t0
        buf.seek(0)
        output = buf.read().decode("utf-8", errors="replace")
    return proc.returncode, elapsed, output


def execute_dag(
    nodes: list[CPMNode],
    package: Path,
    env: dict[str, str],
    jobs: int,
    *,
    use_cpm_priority: bool = True,
) -> tuple[dict[int, int], dict[int, float], list[int]]:
    """Execute the DAG with bounded concurrency using CPM longest-path-first dispatch.

    Returns (exit_codes, durations_s, dispatch_order).
    """
    n = len(nodes)
    jobs = max(1, jobs)
    rem_preds = [len(node.preds) for node in nodes]
    ready: list[tuple] = []
    exit_codes: dict[int, int] = {}
    durations_s: dict[int, float] = {}
    dispatch_order: list[int] = []
    print_lock = threading.Lock()

    def push_ready(idx: int) -> None:
        node = nodes[idx]
        key = (-node.bottom_level, node.slack, -node.duration, idx) if use_cpm_priority else (idx,)
        heapq.heappush(ready, (key, idx))

    for i in range(n):
        if rem_preds[i] == 0:
            push_ready(i)

    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        in_flight: dict[concurrent.futures.Future, int] = {}

        def fill_slots() -> None:
            while ready and len(in_flight) < jobs:
                _, idx = heapq.heappop(ready)
                dispatch_order.append(idx)
                fut = pool.submit(_run_piece, nodes[idx].piece, package, env)
                in_flight[fut] = idx

        fill_slots()
        while in_flight:
            done, _ = concurrent.futures.wait(
                in_flight.keys(),
                return_when=concurrent.futures.FIRST_COMPLETED,
            )
            for fut in done:
                idx = in_flight.pop(fut)
                rc, elapsed, output = fut.result()
                exit_codes[idx] = rc
                durations_s[idx] = elapsed
                with print_lock:
                    print(f"==> {nodes[idx].piece}", flush=True)
                    if output:
                        sys.stdout.write(output)
                        if not output.endswith("\n"):
                            sys.stdout.write("\n")
                        sys.stdout.flush()
                for s in nodes[idx].succs:
                    rem_preds[s] -= 1
                    if rem_preds[s] == 0:
                        push_ready(s)
            fill_slots()

    return exit_codes, durations_s, dispatch_order


def default_jobs() -> int:
    env_val = os.environ.get("RUN_CHECK_PIECES_JOBS")
    if env_val:
        try:
            return max(1, int(env_val))
        except ValueError:
            pass
    return max(1, min(8, os.cpu_count() or 4))


def parse_args(argv: list[str]) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("script", nargs="?", default="check:pieces",
                    help="package.json script holding the && chain (default: check:pieces)")
    ap.add_argument("-j", "--jobs", type=int, default=default_jobs(),
                    help="max concurrent read-only checks (default: min(8, cpu_count))")
    ap.add_argument("--serial", action="store_true", help="run all pieces sequentially (-j 1)")
    ap.add_argument("--plan", action="store_true", help="print CPM DAG schedule without executing")
    ap.add_argument("--json", action="store_true", help="emit machine-readable JSON with --plan")
    ap.add_argument("--timings", type=Path, help="optional JSON file to read/write measured piece timings")
    return ap.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv[1:])
    jobs = 1 if args.serial else max(1, args.jobs)
    package = Path.cwd()
    scripts = read_scripts(package)
    piece_list = pieces(package, args.script)
    barriers, edges = build_dag(piece_list, scripts)
    prior_timings = load_timings(args.timings)
    durations = [estimate_duration(p, prior_timings) for p in piece_list]
    nodes, makespan_lb, critical_path = compute_cpm(piece_list, barriers, edges, durations)

    if args.plan:
        serial_est = round(sum(durations), 3)
        cpm_est = simulate_makespan(nodes, jobs, use_cpm_priority=True)
        naive_est = simulate_makespan(nodes, jobs, use_cpm_priority=False)
        if args.json:
            payload = {
                "script": args.script,
                "jobs": jobs,
                "pieces": len(nodes),
                "edges": len(edges),
                "serial_estimate_s": serial_est,
                "naive_parallel_estimate_s": naive_est,
                "cpm_parallel_estimate_s": cpm_est,
                "critical_path_lower_bound_s": makespan_lb,
                "critical_path": [nodes[i].piece for i in critical_path],
                "schedule": [dataclasses.asdict(node) for node in nodes],
            }
            print(json.dumps(payload, indent=2))
        else:
            print(
                f"CPM DAG plan for {args.script}: {len(nodes)} pieces, {len(edges)} edges, "
                f"j={jobs}, serial~{serial_est:.1f}s, naive~{naive_est:.1f}s, "
                f"cpm~{cpm_est:.1f}s (lower bound C*={makespan_lb:.1f}s)"
            )
            ordered = sorted(nodes, key=lambda nd: (nd.es, -nd.bottom_level, nd.slack, nd.index))
            for nd in ordered:
                tag = "CRIT" if nd.critical else ("BARR" if nd.barrier else "    ")
                print(
                    f"  {tag} idx={nd.index:2d} dur={nd.duration:6.1f}s "
                    f"ES={nd.es:5.1f} EF={nd.ef:5.1f} slack={nd.slack:5.1f} b={nd.bottom_level:5.1f}  {nd.piece}"
                )
        return 0

    env = dict(os.environ, PATH=f"{package / 'node_modules' / '.bin'}{os.pathsep}{os.environ.get('PATH', '')}")
    exit_codes, observed_by_idx, _ = execute_dag(nodes, package, env, jobs, use_cpm_priority=True)

    if args.timings:
        merged = dict(prior_timings)
        for idx, elapsed in observed_by_idx.items():
            merged[piece_list[idx]] = elapsed
        save_timings(args.timings, merged)

    red = [piece_list[i] for i in range(len(piece_list)) if exit_codes.get(i, 1) != 0]
    if red:
        print(f"\n{len(red)} red:", file=sys.stderr)
        for piece in red:
            print(f"  {piece}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
