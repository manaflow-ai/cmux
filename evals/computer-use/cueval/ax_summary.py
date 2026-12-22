# SPDX-License-Identifier: MIT
"""Scores ax-tool.jsonl against prereg-helper-ax.md: python3 -m cueval.ax_summary ax-tool.jsonl [--json]"""

from __future__ import annotations

import json
import math
import statistics
import sys
from collections import defaultdict


def wilson(k: int, n: int, z: float = 1.96) -> tuple[float, float]:
    p, d = k / n, 1 + z * z / n
    mid, half = p + z * z / (2 * n), z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n))
    return (mid - half) / d, (mid + half) / d


def newcombe(k1: int, n1: int, k2: int, n2: int) -> tuple[float, float, float]:
    """First minus second, with the 95% interval (Newcombe's method 10)."""
    p1, p2 = k1 / n1, k2 / n2
    (l1, u1), (l2, u2) = wilson(k1, n1), wilson(k2, n2)
    return p1 - p2, p1 - p2 - math.hypot(p1 - l1, u2 - p2), p1 - p2 + math.hypot(u1 - p1, p2 - l2)


def invalid(r: dict) -> bool:
    """The first copy session ran before the harness knew a full Peekaboo daemon, which refuses every command."""
    return bool(r.get("invalid")) or "registry is at capacity" in json.dumps(r.get("look")) + json.dumps(r.get("reply"))


def cell(rows: list[dict]) -> dict:
    good = [r for r in rows if not invalid(r)]
    n = len(good)
    return {"n": n, "ok": sum(r["ok"] for r in good), "invalid": len(rows) - n,
            "wrong": sum(bool(r.get("wrong")) for r in good), "double": sum(bool(r.get("double")) for r in good),
            "leaked": sum(bool(r.get("leaked")) for r in good), "false_error": sum(bool(r.get("false_error")) for r in good),
            "false_success": sum(bool(r.get("false_success")) for r in good),
            "ms": round(statistics.median([r["total_ms"] for r in good if r["ok"]] or [math.nan]), 1)}


def failure_kind(pane: dict, alone: dict) -> str | None:
    """`pane` when the task passes standalone in more than half of its trials and the pane does worse, `tool` when it fails in both."""
    if not pane["n"] or not alone["n"] or pane["ok"] == pane["n"]:
        return None
    share, base = pane["ok"] / pane["n"], alone["ok"] / alone["n"]
    if base > 0.5 and share < base:
        return "pane"
    return "tool" if base <= 0.5 else None


def summarize(rows: list[dict]) -> dict:
    by = defaultdict(list)
    for r in rows:
        by[r["client"], r["condition"], r["task"]].append(r)
    clients = sorted({k[0] for k in by})
    tasks = list(dict.fromkeys(r["task"] for r in rows))
    out = {}
    for c in clients:
        t = {k: {cond: cell(by[c, cond, k]) for cond in ("direct", "copy", "standalone") if by.get((c, cond, k))} for k in tasks}
        shared = [k for k in tasks if {"direct", "standalone"} <= t[k].keys()]
        sums = {}
        for name, keep in {"all": shared, "without set text": [k for k in shared if not k.startswith("set text")]}.items():
            total = {cond: {f: sum(t[k][cond][f] for k in keep if cond in t[k]) for f in ("n", "ok", "wrong", "double", "leaked", "false_error", "false_success", "invalid")}
                     for cond in ("direct", "copy", "standalone")}
            d, s = total["direct"], total["standalone"]
            total["difference"] = [round(100 * v, 1) for v in newcombe(d["ok"], d["n"], s["ok"], s["n"])] if d["n"] and s["n"] else None
            sums[name] = total
        out[c] = {"tasks": t, "totals": sums,
                  "kinds": {k: failure_kind(t[k]["direct"], t[k]["standalone"]) for k in shared},
                  "copy_kinds": {k: failure_kind(t[k]["copy"], t[k]["standalone"]) for k in shared if "copy" in t[k]}}
    return out


def main(argv: list[str]) -> None:
    rows = [json.loads(line) for line in open(argv[0]) if line.strip()]
    s = summarize(rows)
    if "--json" in argv:
        print(json.dumps(s, indent=1))
        return
    for c, r in s.items():
        for name, t in r["totals"].items():
            print(f"{c:14} {name:17}" + "".join(f" {k} {v['ok']}/{v['n']} (wrong {v['wrong']}, double {v['double']}, leaked {v['leaked']}, "
                  f"false error {v['false_error']}, false success {v['false_success']}, invalid {v['invalid']})" for k, v in t.items() if k != "difference" and v["n"]))
            print(f"{'':14} direct minus standalone, points: {t['difference']}")
        for k, v in r["tasks"].items():
            marks = [f"{x} {v[x]['ok']}/{v[x]['n']} {v[x]['ms']}ms" for x in v]
            print(f"   {k:38} {'  '.join(marks)}  {r['kinds'].get(k) or ''}{' copy:' + r['copy_kinds'][k] if r['copy_kinds'].get(k) else ''}")


if __name__ == "__main__":
    main(sys.argv[1:])
