#!/usr/bin/env python3
"""The dev-loop ceiling: each loop's measured p50 over its simulated stage-floor bound.

Goal dev-loop-ceiling (cmuxterm-hq goals/dev-loop-ceiling.md). Leo: "Dev loop at its theoretical ceiling: a measured and
simulated bound for edit-to-running (web swap, daemon restart, Swift inject, startup-time loop) published, and the
measured p50 within 2x of that bound".

Reads OUT/<loop>.json (schema dev-loop-ceiling/loop/v1, written by scripts/measure/dev-loop/<loop>.sh) and writes
OUT/report.json (dev-loop-ceiling/report/v1). A loop's bound is the critical path of its stage graph with each stage
at its floor (the work that stage cannot avoid with today's toolchain at its smallest recompile unit). The simulated
bound draws every stage's floor from its samples DRAWS times and takes the median critical path, so stages a perfect
pipeline overlaps count once. ratio = p50(end to end) / simulated bound p50. worst_ratio is the goal's number; it is
null unless every loop measured (an unmeasured loop is never a pass).

  scripts/measure/dev-loop/bound.py OUT [--loops web_swap,daemon_restart,...]
"""
from __future__ import annotations

import argparse
import json
import random
import statistics
import sys
from pathlib import Path

LOOPS = ("web_swap", "daemon_restart", "swift_inject", "startup_loop")
DEBUG_LINK = "debug_link"
DRAWS = 10_000
SEED = 20261121  # fixed: the same samples give the same bound
UNATTRIBUTED = "unattributed"


def p50(xs: list[float]) -> float | None:
    return round(statistics.median(xs), 3) if xs else None


def order(graph: dict[str, list[str]]) -> list[str]:
    """The stages in dependency order; raises on a cycle or an unknown dependency."""
    seen: dict[str, int] = {}
    out: list[str] = []

    def visit(s: str) -> None:
        if seen.get(s) == 2:
            return
        if seen.get(s) == 1:
            raise ValueError(f"stage graph has a cycle through {s}")
        if s not in graph:
            raise ValueError(f"stage graph names an unknown stage {s}")
        seen[s] = 1
        for d in graph[s]:
            visit(d)
        seen[s] = 2
        out.append(s)

    for s in graph:
        visit(s)
    return out


def critical_path(graph: dict[str, list[str]], stages: list[str], cost: dict[str, float]) -> float:
    finish: dict[str, float] = {}
    for s in stages:
        finish[s] = cost[s] + max((finish[d] for d in graph[s]), default=0.0)
    return max(finish.values(), default=0.0)


def judge(loop: dict) -> dict:
    """One loop's row: end-to-end p50, deterministic and simulated bound, ratio, and each stage beside its floor."""
    if loop.get("error"):
        return {"measured": False, "why": str(loop["error"])}
    rounds = [r for r in loop.get("rounds") or [] if isinstance(r.get("end_to_end_ms"), (int, float))]
    floors = {k: [float(x) for x in v] for k, v in (loop.get("floors_ms") or {}).items() if v}
    if not rounds:
        return {"measured": False, "why": "no measured rounds"}
    observed: list[str] = []  # in the order the rounds name them, which is the order they ran
    for r in rounds:
        observed += [s for s in (r.get("stages_ms") or {}) if s != UNATTRIBUTED and s not in observed]
    graph = loop.get("graph") or {}
    if not graph:  # no graph given: the observed stages in a plain chain, which never overlaps
        graph = {s: observed[i - 1:i] for i, s in enumerate(observed)}
    graph = {s: list(graph.get(s, [])) for s in set(graph) | set(observed)}
    missing = sorted(s for s in graph if s not in floors)
    if missing:
        return {"measured": False, "why": f"stages without a floor: {', '.join(missing)}"}
    stages = order(graph)
    rng = random.Random(SEED)
    draws = sorted(critical_path(graph, stages, {s: rng.choice(floors[s]) for s in stages}) for _ in range(DRAWS))
    sim = statistics.median(draws)
    det = critical_path(graph, stages, {s: statistics.median(floors[s]) for s in stages})
    e2e = statistics.median(r["end_to_end_ms"] for r in rounds)
    per_stage = {}
    for s in stages + ([UNATTRIBUTED] if any(UNATTRIBUTED in (r.get("stages_ms") or {}) for r in rounds) else []):
        seen = [float(r["stages_ms"][s]) for r in rounds if s in (r.get("stages_ms") or {})]
        f = p50(floors.get(s, []))
        sp = p50(seen)
        per_stage[s] = {"p50_ms": sp, "floor_p50_ms": f,
                        "over_floor_ms": round(sp - f, 3) if sp is not None and f is not None else sp}
    return {
        "measured": True,
        "rounds": len(rounds),
        "end_to_end_p50_ms": round(e2e, 3),
        "bound_ms": round(det, 3),
        "simulated_bound_p50_ms": round(sim, 3),
        "simulated_bound_p10_p90_ms": [round(draws[len(draws) // 10], 3), round(draws[len(draws) * 9 // 10], 3)],
        "ratio": round(e2e / sim, 3) if sim > 0 else None,
        "stages": per_stage,
        "biggest_gap": max(per_stage, key=lambda s: per_stage[s]["over_floor_ms"] or 0.0) if per_stage else None,
        "target": loop.get("target"),
        "graph": graph,
        **({"crates_p50_s": crates} if (crates := crate_p50s(loop)) else {}),
        **({"swap_parts_p50_ms": parts} if (parts := swap_part_p50s(loop)) else {}),
        **({"first_exec": loop["first_exec"]} if loop.get("first_exec") else {}),
        **({"reload_uncovered_p50_ms": unc} if (unc := (loop.get("summary_p50_ms") or {}).get("reload_uncovered_by_process"))
           else {}),
        **({"reload_uncovered_cpu_p50_ms": busy, "reload_uncovered_wall_p50_ms": (loop.get("summary_p50_ms") or {}).get("reload_uncovered"),
            "reload_uncovered_idle_p50_ms": (loop.get("summary_p50_ms") or {}).get("reload_uncovered_idle")}
           if (busy := (loop.get("summary_p50_ms") or {}).get("reload_uncovered_cpu")) else {}),
    }


def judge_debug_link(loop: dict) -> dict:
    """Judge the Debug-build Swift edit loop, whose report has per-arm p50s instead of stage floors."""
    if loop.get("error"):
        return {"measured": False, "why": str(loop["error"])}
    arms = {}
    for name, arm in (loop.get("arms") or {}).items():
        p50_s = arm.get("edit_wall_p50_s") if isinstance(arm, dict) else None
        if isinstance(p50_s, (int, float)):
            arms[name] = {"edit_wall_p50_s": float(p50_s),
                          "edit_categories_p50_s": arm.get("edit_categories_p50_s", {})}
    if not arms:
        return {"measured": False, "why": "no successful debug-link arms"}
    return {"measured": True, "arms": arms, "rounds_per_arm": loop.get("rounds_per_arm")}


def swap_part_p50s(loop: dict) -> dict:
    """The swap stage split by the swapper's own marks (detail.rounds[].swap.trace, seconds), p50 ms per part, plus
    the swapped binary's p50 size: the swap's floor runs a build already started once, the real one a new file."""
    seen: dict[str, list[float]] = {}
    for r in (loop.get("detail") or {}).get("rounds") or []:
        swap = r.get("swap") or {}
        for k, v in (swap.get("trace") or {}).items():
            if isinstance(v, (int, float)):
                seen.setdefault(k, []).append(float(v) * 1000)
        if isinstance(swap.get("cmux-tui_bytes"), int):
            seen.setdefault("binary_bytes", []).append(float(swap["cmux-tui_bytes"]))
    return {k: round(statistics.median(v), 1) for k, v in seen.items()}


def crate_p50s(loop: dict) -> dict:
    """Each rebuilt crate's p50 rustc seconds and start offset across rounds, slowest first (detail.rounds[].crates).

    The compile stage spans every crate the edit reaches, so a ratio alone cannot say which one went slow; this keeps
    the breakdown in report.json beside the stage it explains."""
    seen: dict[str, list[tuple[float, float]]] = {}
    for r in (loop.get("detail") or {}).get("rounds") or []:
        for c in r.get("crates") or []:
            if isinstance(c.get("s"), (int, float)):
                seen.setdefault(f"{c.get('crate')}:{c.get('kind')}", []).append((float(c["s"]), float(c.get("starts_at_s") or 0)))
    rows = {k: {"p50_s": round(statistics.median(s for s, _ in v), 3),
                "starts_at_p50_s": round(statistics.median(t for _, t in v), 3), "rounds": len(v)}
            for k, v in seen.items()}
    return dict(sorted(rows.items(), key=lambda kv: -kv[1]["p50_s"]))


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("out", type=Path)
    ap.add_argument("--loops", default=",".join(LOOPS))
    a = ap.parse_args(argv)
    names = [n for n in a.loops.split(",") if n]
    rows, meta = {}, {}
    for name in names:
        path = a.out / f"{name}.json"
        try:
            loop = json.loads(path.read_text())
            rows[name] = judge_debug_link(loop) if name == DEBUG_LINK else judge(loop)
            meta = meta or {k: loop.get(k) for k in ("commit", "host")}
        except (OSError, ValueError, KeyError, TypeError) as e:
            rows[name] = {"measured": False, "why": f"{path.name}: {e}"}
    requested = set(names)
    complete_shape = requested in (set(LOOPS), {DEBUG_LINK}, set(LOOPS) | {DEBUG_LINK})
    complete = all(r["measured"] for r in rows.values()) and complete_shape
    ratios = {n: r["ratio"] for n, r in rows.items() if r["measured"] and r.get("ratio") is not None}
    worst = max(ratios, key=ratios.get) if ratios else None
    report = {
        "schema": "dev-loop-ceiling/report/v1",
        **meta,
        "complete": complete,
        "worst_ratio": ratios[worst] if complete and worst else None,
        "worst_loop": worst,
        "worst_ratio_measured": ratios[worst] if worst else None,
        "loops": rows,
    }
    (a.out / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    for n, r in rows.items():
        if n == DEBUG_LINK and r["measured"]:
            print(f"DLC-DEBUG-LINK: " + json.dumps(r["arms"], separators=(",", ":")))
        elif r["measured"]:
            print(f"DLC {n}: p50 {r['end_to_end_p50_ms']:.0f} ms, bound {r['simulated_bound_p50_ms']:.0f} ms, "
                  f"ratio {r['ratio']}x, biggest gap {r['biggest_gap']}")
            # Each stage's p50 over its floor p50, in the log: a step that keeps no artifact still shows which stage
            # moved the bound (step 541da26f: daemon bound 2.2 s -> 13.0 s with no per-stage numbers left anywhere).
            print(f"DLC-STAGES {n}: " + ", ".join(f"{s} {v['p50_ms']}/{v['floor_p50_ms']}"
                                                  for s, v in r["stages"].items()))
            # The swap split by the swapper's marks and the new binary's first exec: the stage a 4.85x daemon
            # ratio blamed (step d00331fd, swap) kept no artifact, so its parts went unread.
            if r.get("swap_parts_p50_ms"):
                print(f"DLC-SWAP {n}: " + json.dumps(r["swap_parts_p50_ms"], separators=(",", ":")))
            # startup_loop's unattributed reload time by the process (and script) running it: the 32 s of step
            # 4d20a89e named only "Python 12.6 s, git 4.1 s, grep 3.2 s", and its per-round detail kept no artifact.
            if r.get("reload_uncovered_p50_ms"):
                print(f"DLC-UNCOVERED {n}: " + json.dumps(dict(list(r["reload_uncovered_p50_ms"].items())[:16]),
                                                          separators=(",", ":")))
            # The same time by who used CPU in it, and how much of it nothing under reload.sh worked (idle): the
            # newest-live names above credit a lingering helper or a wrapper's heartbeat subshell with every quiet moment.
            if r.get("reload_uncovered_cpu_p50_ms"):
                print(f"DLC-UNCOVERED-CPU {n}: wall {r.get('reload_uncovered_wall_p50_ms')} idle {r.get('reload_uncovered_idle_p50_ms')} "
                      + json.dumps(dict(list(r["reload_uncovered_cpu_p50_ms"].items())[:16]), separators=(",", ":")))
            if r.get("first_exec"):
                fe = {k: v for k, v in r["first_exec"].items() if k != "segments"}
                print(f"DLC-FIRST-EXEC {n}: " + json.dumps(fe, separators=(",", ":")))
        else:
            print(f"DLC {n}: UNMEASURED ({r['why']})")
    print(f"DLC-WORST-RATIO {report['worst_ratio'] if complete else 'UNMEASURED'}")
    return 0 if complete else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
