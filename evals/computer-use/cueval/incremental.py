# SPDX-License-Identifier: MIT
"""Incremental runs: run only the cases whose inputs changed or whose last verdict was not a pass.

Every (arm, task) case gets an inputs hash: the task's spec, the arm's spec, the agent and model, the
system prompt, the harness files every trial runs through, the fixture programs the task starts, and the
driver under test (the bytes of the arm's server binary, or CUEVAL_DRIVER_REV when the caller names the
build). The ledger (default out/ledger.json) keeps, per case, the hash its last run had and that run's
verdict. A case is skipped when its hash is unchanged, every trial of its last run passed, it ran at least
as many trials as asked, and that verdict is younger than CUEVAL_INCREMENTAL_MAX_AGE_DAYS (7): what the
model or the OS does drifts even when nothing here changed, and none of its last CUEVAL_RETIRE_N (3) runs
failed or was partial. Failed, partial and flaky cases always run again.

Retired: a case whose last CUEVAL_RETIRE_N runs all passed every trial with this same inputs hash is retired
and skipped with no age bound, until an input changes (task, arm, agent, model, prompt, harness, fixture,
driver). Its ledger entry keeps the rev it retired at and its streak; the scoreboard counts it apart.
Leo, 2026-12-16: "if things pass and it's not unreliable, we should just retire-ish some of it". N is 3: a
case that fails one trial in three passes three runs of three trials in a row with (2/3)^9, about 3%.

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
RETIRE_ENV = "CUEVAL_RETIRE_N"


def retire_n() -> int:
    return max(1, int(os.environ.get(RETIRE_ENV, "3")))


_DIGEST_CACHE: dict[str, tuple[int, int, int, str]] = {}
_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")


def _file_digest(path: str) -> str:
    try:
        st = os.stat(path)
    except OSError:
        _DIGEST_CACHE.pop(path, None)
        return "missing"
    cached = _DIGEST_CACHE.get(path)
    if cached is not None and cached[0] == st.st_mtime_ns and cached[1] == st.st_size and cached[2] == st.st_ino:
        return cached[3]
    try:
        with open(path, "rb") as f:
            if _HAS_FILE_DIGEST:
                digest = hashlib.file_digest(f, "sha256").hexdigest()
            else:
                h = hashlib.sha256()
                for block in iter(lambda: f.read(1 << 18), b""):
                    h.update(block)
                digest = h.hexdigest()
    except OSError:
        _DIGEST_CACHE.pop(path, None)
        return "missing"
    _DIGEST_CACHE[path] = (st.st_mtime_ns, st.st_size, st.st_ino, digest)
    return digest


def _scandir_files(root: str) -> list[str]:
    found: list[str] = []
    stack = [root]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        else:
                            found.append(entry.path)
                    except OSError:
                        continue
        except OSError:
            continue
    found.sort()
    return found


def fixture_files(task: dict, platform: str | None) -> list[str]:
    """The fixture programs a task starts (platform_env.start_fixture's choice)."""
    names, extra = set(), []
    for s in task.get("setup", []):
        kind = s.get("fixture")
        if kind == "site":
            # the server and every page of the site: a changed page reruns only the tasks that serve it
            from .tasks import site_root
            names.add("web_site.py")
            root = site_root(task, s["site"])
            extra += _scandir_files(root)
        elif kind == "upload":
            names.add("web_upload.py")
        elif kind in ("catalog", "prefs") or (kind == "form" and platform == "macos"):
            names.add("web_app.py")
        elif kind == "web":
            names.add("web_form.py")
        elif kind:
            names.add("fixture_app.py")
    return [os.path.join(ROOT, "fixtures", n) for n in sorted(names)] + extra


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
    n_retire = retire_n()
    run, carried = [], []
    for arm_id, task_id, digest in cases:
        last = ledger.get("cases", {}).get(key(arm_id, task_id))
        same = bool(last) and last.get("hash") == digest and last.get("verdict") == "pass" \
            and int(last.get("n", 0)) >= trials
        reason = None
        if same and int(last.get("streak", 0)) >= n_retire:
            reason = "retired"
        elif (same and _age_days(last.get("at"), now) <= max_age_days
              and all(v == "pass" for v in (last.get("recent") or ["pass"])[-n_retire:])):
            reason = "unchanged"
        if reason:
            carried.append({"arm": arm_id, "task": task_id, "hash": digest, "reason": reason, **{
                k: last.get(k) for k in ("verdict", "ok", "n", "partial", "wall_s", "tokens", "run_id", "at", "rev",
                                         "model", "streak", "retired_rev")}})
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
    n_retire = retire_n()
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
        prev = ledger.setdefault("cases", {}).get(k) or {}
        verdict = verdict_of(rs)
        same = prev.get("hash") == hashes[k] and prev.get("verdict") == "pass"
        streak = (int(prev.get("streak", 0)) if same else 0) + 1 if verdict == "pass" else 0
        retired_rev = (prev.get("retired_rev") if same and prev.get("retired_rev") else rev) \
            if streak >= n_retire else None
        ledger["cases"][k] = {
            "streak": streak, "retired_rev": retired_rev,
            "recent": ((prev.get("recent") or []) + [verdict])[-n_retire:],
            "hash": hashes[k], "verdict": verdict, "ok": sum(bool(r.get("success")) for r in rs),
            "n": len(rs), "partial": round(sum(parts) / len(parts), 3) if parts else None,
            "wall_s": round(sum(walls), 2), "tokens": sum(toks) if toks else None,
            "run_id": rs[-1].get("run_id"), "model": rs[-1].get("model"), "at": at, "rev": rev}
    return ledger


def record_results(results_path: str, ledger_path: str, run_id: str | None = None, rev: str | None = None,
                   max_turns_cap: int | None = None) -> tuple[str | None, int]:
    """Fold one run of RESULTS_PATH (results.jsonl) into the ledger at LEDGER_PATH and save it.

    For trials an agent did outside `cueval run`: an agent that does each task itself writes the rows, so the
    runner never records them and none of those cases would ever carry or retire. Each case's hash is
    taken with the row's own agent, model and platform, so `cueval plan --agent AGENT --incremental LEDGER`
    carries the same cases next time. RUN_ID defaults to the newest run in the file; skipped rows (a trial
    that could not run here) are not verdicts and are left out. Returns (the run folded, cases recorded)."""
    from . import arms as armsmod
    from . import tasks as tasksmod
    with open(results_path) as f:
        rows = [r for r in map(json.loads, filter(str.strip, f)) if r.get("tier", "agent") == "agent"]
    run_id = run_id or (rows[-1].get("run_id") if rows else None)
    mine = [r for r in rows if r.get("run_id") == run_id and "skipped" not in r and r.get("arm") and r.get("task")]
    tasks = {t["id"]: t for t in tasksmod.load_tasks(split="all")}
    hashes: dict[str, str] = {}
    arm_cache: dict[str, tuple[dict, str]] = {}
    for r in mine:
        k = key(r["arm"], r["task"])
        if k in hashes or r["task"] not in tasks:
            continue
        arm_id = r["arm"]
        cached_arm = arm_cache.get(arm_id)
        if cached_arm is None:
            arm_obj = armsmod.load_arm(arm_id)
            cached_arm = (arm_obj, driver_id(arm_obj))
            arm_cache[arm_id] = cached_arm
        plat = r.get("platform")
        hashes[k] = case_hash(tasks[r["task"]], cached_arm[0], str(r.get("agent")),
                              str(r.get("model")), None if plat == "fake" else plat, max_turns_cap,
                              driver=cached_arm[1])
    ledger = record(load(ledger_path), mine, hashes, rev=rev)
    save(ledger_path, ledger)
    return run_id, len(hashes)
