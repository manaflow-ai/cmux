# SPDX-License-Identifier: MIT
"""Descriptive timing and usage tables for individual evaluation run/arm pairs."""
from __future__ import annotations

from collections import defaultdict
from statistics import median


def _p50(values, fmt="{:.0f}") -> str:
    known = [v for v in values if v is not None]
    return fmt.format(median(known)) if known else "-"


def _tokens(row: dict) -> int | None:
    inp, out = row.get("input_tokens"), row.get("output_tokens")
    return inp + out if inp is not None and out is not None else None


def task_tables(rows: list[dict]) -> list[str]:
    """Keep all scored trials visible, without pooling arms or separate runs."""
    groups = defaultdict(list)
    for row in rows:
        groups[(row["run_id"], row["arm"])].append(row)
    out = []
    header = (f"{'task':28} {'ok':>7} {'p50 wall':>9} {'p50 agent':>9} {'p50 think':>9} "
              f"{'p50 tool':>9} {'p50 calls':>9} {'p50 turns':>9} {'p50 tok':>9} {'tok n':>7} "
              f"{'p50 img tok':>11} {'no_eff':>6} {'rep':>4} {'cost':>8}")
    for (run, arm), group in sorted(groups.items()):
        turns = sorted({(r.get("meta") or {}).get("turn_count_kind") or "legacy/unspecified" for r in group})
        out += ["", f"Run {run} | arm {arm} | turn count: {', '.join(turns)}",
                "Medians over all scored attempts with known values; tok n = complete token records / trials.",
                header, "-" * len(header)]
        tasks = defaultdict(list)
        for row in group:
            tasks[row["task"]].append(row)
        buckets = [(task, tasks[task]) for task in sorted(tasks)] + [("[arm total]", group)]
        for task, rs in buckets:
            tokens = [_tokens(r) for r in rs]
            costs = [r["cost_usd"] for r in rs if r.get("cost_usd") is not None]
            cost = f"${sum(costs):.2f}" if costs else "-"
            count = len(rs)
            ok = sum(bool(r["success"]) for r in rs)
            coverage = sum(v is not None for v in tokens)
            vals = [task, f"{ok}/{count}",
                    _p50([r.get("wall_s") for r in rs], "{:.1f}"),
                    _p50([r.get("agent_wall_s") for r in rs], "{:.1f}"),
                    _p50([r.get("think_time_s") for r in rs], "{:.1f}"),
                    _p50([r.get("tool_time_s") for r in rs], "{:.1f}"),
                    _p50([r.get("steps") for r in rs]), _p50([r.get("turns") for r in rs]),
                    _p50(tokens), f"{coverage}/{count}", _p50([r.get("image_est_tokens") for r in rs]),
                    str(sum(r.get("no_effect") or 0 for r in rs)),
                    str(sum(r.get("repeats") or 0 for r in rs)), cost]
            widths = [28, 7, 9, 9, 9, 9, 9, 9, 9, 7, 11, 6, 4, 8]
            out.append(f"{vals[0]:<28} " + " ".join(f"{v:>{w}}" for v, w in zip(vals[1:], widths[1:])))
    return out
