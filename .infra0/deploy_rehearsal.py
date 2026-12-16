#!/usr/bin/env python3
"""Run deploy failure rehearsals against a projected state, faster than real time."""
from __future__ import annotations
import argparse, json, subprocess, time
from pathlib import Path

DEFAULT_MANIFEST = Path(__file__).with_name("deploy_rehearsal_cases.json")

def _head(root: Path) -> str:
    try:
        return subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return "unknown"

def _signal(case: dict) -> str | None:
    kind = case.get("kind")
    state = case.get("state") or {}
    if kind == "dirty_tree":
        return "dirty-tree refusal" if state.get("dirty") else None
    if kind == "cache_route":
        routes = state.get("routes") or {}
        target = routes.get("artifact")
        return "broken cache route" if not target or target not in routes else None
    if kind == "scaler":
        return "float + NoneType scaler crash" if state.get("scale") is None else None
    if kind == "route_loop":
        routes = state.get("routes") or {}
        for start in routes:
            seen = set(); node = start
            while node in routes and node not in seen:
                seen.add(node); node = routes[node]
            if node in seen:
                return "route loop"
    return None

def run(root: Path, manifest: Path) -> tuple[int, dict]:
    spec = json.loads(manifest.read_text())
    if spec.get("schema") != 1 or not isinstance(spec.get("cases"), list) or not spec["cases"]:
        raise ValueError("rehearsal manifest must have schema 1 and cases")
    began = time.perf_counter(); rows = []; first = None; failed = []
    for case in spec["cases"]:
        started = time.perf_counter(); got = _signal(case); elapsed = (time.perf_counter() - started) * 1000
        want = case.get("signal")
        ok = got == want
        if not ok: failed.append(case.get("id", "unnamed"))
        elif first is None: first = elapsed
        rows.append({"id": case.get("id"), "source": case.get("source"), "signal": got, "expected": want,
                     "elapsed_ms": round(elapsed, 3), "ok": ok})
    report = {"schema": 1, "tree": _head(root), "elapsed_ms": round((time.perf_counter() - began) * 1000, 3),
              "first_failure_ms": first, "cases": rows, "failed": failed}
    return (1 if failed else 0), report

def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--root", type=Path, default=Path.cwd())
    ap.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST)
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    try:
        rc, report = run(a.root, a.manifest)
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        report = {"schema": 1, "error": str(exc)}; rc = 2
    print(json.dumps(report, sort_keys=True) if a.json else ("rehearsal: " + ("PASS" if rc == 0 else "FAIL") + " " + json.dumps(report, sort_keys=True)))
    return rc

if __name__ == "__main__":
    raise SystemExit(main())
