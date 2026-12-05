#!/usr/bin/env python3
"""Would the `cmux-tui-sdks / protocol contract` job have caught its base-red culprits at pull request time?

On pull requests into feat-cmux-next that job is skipped unless the PR is labelled full-ci (Tier A of
scripts/ci/affected-jobs.json pull_request_skip); the post-merge batch runs it. Every one of its steps is a Python (or
bash) check with no toolchain build. This replays them locally, with no GitHub read:

For each NOW base-red row naming `cmux-tui-sdks / protocol contract` it finds the culprit PR's squash commit on
feat-cmux-next (`git log --grep "(#N)"`), and at that commit and at its parent runs the job's `run:` steps read from
.github/workflows/cmux-tui-sdks.yml at that commit (the setup, routing and PyYAML-install steps are left out). A row
is `caught` when a step fails at the culprit and passed at its parent: the job, run on the culprit PR, would have gone
red. `not_caught`: no step went from pass to fail (the break came from a later commit, the environment, or a job other
than this one). `no_commit`: the culprit commit is not in the local history.

    tools/now json > now.json   # or any now.json with base_red_rate.rows
    python3 scripts/measure/protocol_contract_replay.py --now now.json [--json] [--repo .] [--jobs 4]

Any other Tier A job replays the same way, e.g. the cmux-tui-spec ones:

    ... --check "cmux-tui-spec / inventory" --workflow .github/workflows/cmux-tui-spec.yml --job inventory
    ... --check "cmux-tui-spec / api-compat" --workflow .github/workflows/cmux-tui-spec.yml --job api-compat

Each row prints the seconds the parent and the culprit replays took (the job's cost at PR time, less runner setup).
It creates one detached git worktree per --jobs worker under a temporary directory and removes them after.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import queue
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

CHECK = "cmux-tui-sdks / protocol contract"
WORKFLOW = ".github/workflows/cmux-tui-sdks.yml"
JOB = "contract"
SKIP_STEPS = {"Detect SDK package inputs", "Which jobs can the change affect (crate graph)",
              "Install workflow guard dependencies", "Cap cargo jobs at this runner's memory"}


def git(repo: Path, *args: str, check: bool = True) -> str:
    # No hooks: a checkout hook (worktree adoption, sparse setup) costs more than the replayed steps themselves.
    return subprocess.run(["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", *args], check=check,
                          capture_output=True, text=True).stdout


def contract_steps(workflow_text: str, job_id: str = JOB) -> list[tuple[str, str, dict, str]]:
    """The job's `run:` steps as (name, script, env, working-directory), in order, setup and routing left out."""
    import yaml

    doc = yaml.safe_load(workflow_text)
    job = (doc.get("jobs") or {}).get(job_id) or {}
    out = []
    for step in job.get("steps") or []:
        if "run" not in step or step.get("name") in SKIP_STEPS:
            continue
        env = {k: str(v) for k, v in (step.get("env") or {}).items() if "${{" not in str(v)}
        out.append((step.get("name") or step["run"].splitlines()[0], step["run"], env,
                    step.get("working-directory") or "."))
    return out


def rows_for_check(now: dict, check: str = CHECK) -> list[dict]:
    rows = (now.get("base_red_rate") or {}).get("rows") or []
    return [r for r in rows if any(c.endswith(check) for c in (r.get("checks") or []))]


def culprit_commit(repo: Path, pr, ref: str) -> str | None:
    if not pr:
        return None
    out = git(repo, "log", ref, "--format=%H", "-1", "--fixed-strings", f"--grep=(#{pr})", check=False).strip()
    return out or None


FAIL_LINE = re.compile(r"^(FAIL|ERROR): (.*)$|^not ok .*$|^FAILED .*$", re.M)


def failing_tests(output: str) -> set[str]:
    """unittest's `FAIL: name` / `ERROR: name` lines (and pytest/TAP-style ones): which tests a step failed on."""
    return {m.group(0).strip() for m in FAIL_LINE.finditer(output)}


STOPPING = threading.Event()
RUNNING: set[subprocess.Popen] = set()


def run_step(script: str, cwd: Path, env: dict, timeout: int) -> tuple[int, str]:
    """One step in its own process group, stdin closed as on a runner (a step reading stdin must not wait on ours);
    the step's whole group is killed at its timeout or when the replay is stopped."""
    p = subprocess.Popen(["bash", "-eo", "pipefail", "-c", script], cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
    RUNNING.add(p)
    try:
        out, _ = p.communicate(timeout=timeout)
        return p.returncode, out or ""
    except subprocess.TimeoutExpired:
        kill_group(p)
        p.communicate()
        return 124, ""
    finally:
        RUNNING.discard(p)


def kill_group(p: subprocess.Popen) -> None:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def stop(*_) -> None:
    """SIGTERM (a timeout(1) bound): kill the running steps so the workers return, then exit through the cleanup."""
    STOPPING.set()
    for p in list(RUNNING):
        kill_group(p)
    raise SystemExit(143)


def run_steps(wt: Path, sha: str, timeout: int, workflow: str = WORKFLOW, job_id: str = JOB) -> dict[str, set[str]]:
    """Check SHA out in the worktree WT and run the contract steps; returns {failed step: its failing test lines}
    (a failed step that names no test maps to {"<step exit>"})."""
    git(wt, "checkout", "-q", "--force", "--detach", sha)
    subprocess.run(["git", "-C", str(wt), "clean", "-qfdx", "-e", ".venv", "-e", "target"], check=False,
                   capture_output=True)
    failed: dict[str, set[str]] = {}
    for name, script, env, wd in contract_steps((wt / workflow).read_text(), job_id):
        if STOPPING.is_set():
            raise SystemExit(143)
        rc, out = run_step(script, wt / wd, {**os.environ, "GITHUB_WORKSPACE": str(wt), **env}, timeout)
        if rc != 0:
            failed[name] = failing_tests(out) or {"<step exit>"}
    return failed


def judge(at_culprit: dict[str, set[str]], at_parent: dict[str, set[str]]) -> tuple[str, list[str]]:
    """caught: a step that passed at the parent fails at the culprit (the job flips green to red on the PR).
    caught_on_red: no step flips, but a step already failing at the parent fails on a new test (the PR adds a red to a
    job that was red before it: a PR-time run would show red either way). not_caught: neither."""
    new_steps = [s for s in at_culprit if s not in at_parent]
    if new_steps:
        return "caught", new_steps
    added = [f"{s}: {t}" for s in at_culprit for t in sorted(at_culprit[s] - at_parent.get(s, set()))]
    return ("caught_on_red", added) if added else ("not_caught", [])


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--now", required=True)
    ap.add_argument("--repo", default=".")
    ap.add_argument("--ref", default="origin/feat-cmux-next")
    ap.add_argument("--step-timeout", type=int, default=300)
    ap.add_argument("--check", default=CHECK, help="row check suffix, e.g. 'cmux-tui-spec / api-compat'")
    ap.add_argument("--workflow", default=WORKFLOW)
    ap.add_argument("--job", default=JOB, help="job id in --workflow")
    ap.add_argument("--jobs", type=int, default=1, help="culprits replayed at once, one worktree each")
    ap.add_argument("--limit", type=int, default=0, help="replay at most N distinct culprits")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    # A bound's SIGTERM (timeout(1)) runs the cleanup below like Ctrl-C does, so no worktree is left behind.
    signal.signal(signal.SIGTERM, stop)
    repo = Path(a.repo).resolve()
    now = json.loads(Path(a.now).read_text())
    results: list = []
    replay(repo, now, a, results)
    report(results, a.json)
    return 0


def replay_pair(wt: Path, sha: str, a) -> dict:
    t0 = time.monotonic()
    at_parent = run_steps(wt, sha + "^", a.step_timeout, a.workflow, a.job)
    t1 = time.monotonic()
    at_culprit = run_steps(wt, sha, a.step_timeout, a.workflow, a.job)
    verdict, new = judge(at_culprit, at_parent)
    return {"culprit_sha": sha[:12], "verdict": verdict, "new_failures": new,
            "parent_s": round(t1 - t0), "culprit_s": round(time.monotonic() - t1)}


def remove_worktrees(repo: Path, under: Path) -> None:
    """Every worktree under UNDER, including one a stop cut off mid-`worktree add` (left locked, not yet tracked)."""
    for line in git(repo, "worktree", "list", "--porcelain", check=False).splitlines():
        path = line.removeprefix("worktree ")
        if line.startswith("worktree ") and Path(path).is_relative_to(under):
            git(repo, "worktree", "remove", "--force", "--force", path, check=False)
    git(repo, "worktree", "prune", check=False)


def replay(repo: Path, now: dict, a, results: list) -> None:
    """Each distinct culprit commit is replayed once (parent, then culprit), --jobs at a time, each worker in its own
    detached worktree under a temporary directory that is removed after."""
    rows = rows_for_check(now, a.check)
    shas = {id(r): culprit_commit(repo, r.get("culprit_pr"), a.ref) for r in rows}
    todo = list(dict.fromkeys(s for s in shas.values() if s))
    if a.limit:
        todo = todo[:a.limit]
    done: dict[str, dict] = {}
    pool: queue.Queue = queue.Queue()
    tmp = tempfile.TemporaryDirectory(prefix="pc-replay-")
    made = []
    try:
        for i in range(max(1, min(a.jobs, len(todo)))):
            wt = Path(tmp.name) / f"wt{i}"
            git(repo, "worktree", "add", "--detach", "-q", str(wt), a.ref)
            made.append(wt)
            pool.put(wt)

        def work(sha: str) -> None:
            wt = pool.get()
            try:
                done[sha] = replay_pair(wt, sha, a)
            finally:
                pool.put(wt)
            print(json.dumps(done[sha]), file=sys.stderr, flush=True)

        with concurrent.futures.ThreadPoolExecutor(max_workers=len(made) or 1) as ex:
            list(ex.map(work, todo))
    finally:
        remove_worktrees(repo, Path(tmp.name))
        tmp.cleanup()
    for r in rows:
        res = {"fix_pr": r.get("pr"), "culprit_pr": r.get("culprit_pr"), "date": r.get("date")}
        sha = shas[id(r)]
        res.update(done.get(sha) or {"verdict": "no_commit" if not sha else "not_replayed"})
        results.append(res)


def report(results: list, as_json: bool) -> None:
    counts = {}
    for r in results:
        counts[r["verdict"]] = counts.get(r["verdict"], 0) + 1
    if as_json:
        print(json.dumps({"rows": results, "counts": counts}, indent=1))
    else:
        for r in results:
            print(f"{r.get('date','')[:16]}  fix #{r['fix_pr']}  culprit #{r['culprit_pr']}  {r['verdict']}"
                  f"  {r.get('parent_s', '-')}s/{r.get('culprit_s', '-')}s"
                  f"  {'; '.join(r.get('new_failures') or [])}")
        print("counts:", counts)


if __name__ == "__main__":
    sys.exit(main())
