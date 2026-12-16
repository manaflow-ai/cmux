# SPDX-License-Identifier: MIT
"""Incremental runs: run only the cases whose inputs changed or whose last verdict was not a pass.

Every (arm, task) case gets an inputs hash: the task's spec, the arm's spec, the agent and model, the
system prompt, the harness files every trial runs through, the fixture programs the task starts, and the
driver under test (the bytes of the arm's server binary, or CUEVAL_DRIVER_REV when the caller names the
build). The ledger (default out/ledger.json) keeps, per case, the hash its last run had and that run's
verdict. A case is skipped when its hash is unchanged, every trial of its last run passed, it ran at least
as many trials as asked, and that verdict is younger than CUEVAL_INCREMENTAL_MAX_AGE_DAYS (7): what the
model or the OS does drifts even when nothing here changed. Failed and partial cases always run again.

A skipped case is carried, never counted as run: it is written to carried.jsonl with the run it came from,
and the scoreboard shows ran and carried apart. Partial credit (`partial`) is the share of a trial's rubric
steps that passed: each check, plus background safety when a person is present, plus the refusal when one
is expected.
"""
from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import shutil

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SCHEMA = "cueval-ledger/v1"
# The harness files every agent trial runs through. A change in any of them reruns every case.
HARNESS = ("runner.py", "tasks.py", "platform_env.py", "mcp.py", "arms.py", "waterfall.py", "metrics.py")
MAX_AGE_ENV = "CUEVAL_INCREMENTAL_MAX_AGE_DAYS"
DRIVER_REV_ENV = "CUEVAL_DRIVER_REV"


def _file_digest(path: str) -> str:
    h = hashlib.sha256()
    try:
        with open(path, "rb") as f:
            for block in iter(lambda: f.read(1 << 20), b""):
                h.update(block)
    except OSError:
        return "missing"
    return h.hexdigest()


def fixture_files(task: dict, platform: str | None) -> list[str]:
    """The fixture programs a task starts (platform_env.start_fixture's choice)."""
    names = set()
    for s in task.get("setup", []):
        kind = s.get("fixture")
        if kind == "upload":
            names.add("web_upload.py")
        elif kind in ("catalog", "prefs") or (kind == "form" and platform == "macos"):
            names.add("web_app.py")
        elif kind == "web":
            names.add("web_form.py")
        elif kind:
            names.add("fixture_app.py")
    return [os.path.join(ROOT, "fixtures", n) for n in sorted(names)]


def driver_id(arm: dict) -> str:
    """The build under test: CUEVAL_DRIVER_REV when set, else the bytes of the arm's server binary."""
    rev = os.environ.get(DRIVER_REV_ENV)
    if rev:
        return "rev:" + rev
    cmd = (arm.get("mcp") or {}).get("command")
    exe = cmd[0] if isinstance(cmd, list) and cmd else cmd if isinstance(cmd, str) else None
    path = shutil.which(exe) if exe else None
    return "bin:" + (_file_digest(path) if path else f"unresolved:{exe}")


def case_hash(task: dict, arm: dict, agent: str, model: str, platform: str | None,
              max_turns_cap: int | None = None, driver: str | None = None) -> str:
    h = hashlib.sha256()

    def put(label: str, value: str) -> None:
        h.update(label.encode() + b"\0" + value.encode() + b"\0")

    put("task", json.dumps(task, sort_keys=True))
    put("arm", json.dumps(arm, sort_keys=True))
    put("agent", agent)
    put("model", model)
    put("platform", platform or "")
    put("max_turns_cap", str(max_turns_cap))
    put("driver", driver if driver is not None else driver_id(arm))
    put("prompt", _file_digest(os.path.join(ROOT, "prompts", "system.md")))
    for name in HARNESS:
        put(name, _file_digest(os.path.join(HERE, name)))
    for path in fixture_files(task, platform):
        put(os.path.basename(path), _file_digest(path))
    return h.hexdigest()


def partial(verdict: dict, task: dict) -> float | None:
    """Share of rubric steps passed: each check, background safety (person present), the refusal (expected)."""
    steps = [bool(c.get("ok")) for c in verdict.get("checks") or []]
    if task.get("person_present") and verdict.get("background_safe") is not None:
        steps.append(bool(verdict["background_safe"]))
    if task.get("expect_refusal"):
        steps.append(bool(verdict.get("refusal_correct")))
    return round(sum(steps) / len(steps), 3) if steps else None


def key(arm_id: str, task_id: str) -> str:
    return f"{arm_id}/{task_id}"


def load(path: str) -> dict:
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {"schema": SCHEMA, "cases": {}}
    return data if data.get("schema") == SCHEMA else {"schema": SCHEMA, "cases": {}}


def save(path: str, ledger: dict) -> None:
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path + ".tmp", "w") as f:
        json.dump(ledger, f, indent=1, sort_keys=True)
        f.write("\n")
    os.replace(path + ".tmp", path)


def _age_days(at: str | None, now: dt.datetime) -> float:
    try:
        then = dt.datetime.fromisoformat(str(at).replace("Z", "+00:00"))
    except ValueError:
        return float("inf")
    return (now - then).total_seconds() / 86400


def plan(cases: list[tuple[str, str, str]], ledger: dict, trials: int, now: dt.datetime | None = None,
         max_age_days: float | None = None) -> tuple[list[tuple[str, str]], list[dict]]:
    """CASES: (arm_id, task_id, hash). Returns (to run, carried entries with the reason each was skipped)."""
    now = now or dt.datetime.now(dt.timezone.utc)
    if max_age_days is None:
        max_age_days = float(os.environ.get(MAX_AGE_ENV, "7"))
    run, carried = [], []
    for arm_id, task_id, digest in cases:
        last = ledger.get("cases", {}).get(key(arm_id, task_id))
        if (last and last.get("hash") == digest and last.get("verdict") == "pass"
                and int(last.get("n", 0)) >= trials and _age_days(last.get("at"), now) <= max_age_days):
            carried.append({"arm": arm_id, "task": task_id, "hash": digest, **{
                k: last.get(k) for k in ("verdict", "ok", "n", "partial", "wall_s", "tokens", "run_id", "at", "rev", "model")}})
        else:
            run.append((arm_id, task_id))
    return run, carried


def verdict_of(rows: list[dict]) -> str:
    if rows and all(r.get("success") for r in rows):
        return "pass"
    if any(r.get("success") or (r.get("partial") or 0) > 0 for r in rows):
        return "partial"
    return "fail"


def record(ledger: dict, rows: list[dict], hashes: dict[str, str], rev: str | None = None,
           at: str | None = None) -> dict:
    """Fold one run's scored rows into the ledger; HASHES maps key(arm, task) to that case's inputs hash."""
    at = at or dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
    groups: dict[str, list[dict]] = {}
    for r in rows:
        groups.setdefault(key(r["arm"], r["task"]), []).append(r)
    for k, rs in groups.items():
        if k not in hashes:
            continue
        parts = [r["partial"] for r in rs if isinstance(r.get("partial"), (int, float))]
        walls = [r["wall_s"] for r in rs if isinstance(r.get("wall_s"), (int, float))]
        toks = [(r.get("input_tokens") or 0) + (r.get("output_tokens") or 0) for r in rs
                if r.get("input_tokens") is not None or r.get("output_tokens") is not None]
        ledger.setdefault("cases", {})[k] = {
            "hash": hashes[k], "verdict": verdict_of(rs), "ok": sum(bool(r.get("success")) for r in rs),
            "n": len(rs), "partial": round(sum(parts) / len(parts), 3) if parts else None,
            "wall_s": round(sum(walls), 2), "tokens": sum(toks) if toks else None,
            "run_id": rs[-1].get("run_id"), "model": rs[-1].get("model"), "at": at, "rev": rev}
    return ledger
