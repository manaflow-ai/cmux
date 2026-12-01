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
    python3 scripts/measure/protocol_contract_replay.py --now now.json [--json] [--repo .]

It creates a detached git worktree per commit under a temporary directory and removes it after.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

CHECK = "cmux-tui-sdks / protocol contract"
WORKFLOW = ".github/workflows/cmux-tui-sdks.yml"
JOB = "contract"
SKIP_STEPS = {"Detect SDK package inputs", "Which jobs can the change affect (crate graph)",
              "Install workflow guard dependencies"}


def git(repo: Path, *args: str, check: bool = True) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=check, capture_output=True, text=True).stdout


def contract_steps(workflow_text: str) -> list[tuple[str, str, dict]]:
    """The contract job's `run:` steps as (name, script, env), in order, setup and routing left out."""
    import yaml

    doc = yaml.safe_load(workflow_text)
    job = (doc.get("jobs") or {}).get(JOB) or {}
    out = []
    for step in job.get("steps") or []:
        if "run" not in step or step.get("name") in SKIP_STEPS:
            continue
        env = {k: str(v) for k, v in (step.get("env") or {}).items() if "${{" not in str(v)}
        out.append((step.get("name") or step["run"].splitlines()[0], step["run"], env))
    return out


def rows_for_check(now: dict) -> list[dict]:
    rows = (now.get("base_red_rate") or {}).get("rows") or []
    return [r for r in rows if any(CHECK in c for c in (r.get("checks") or []))]


def culprit_commit(repo: Path, pr, ref: str) -> str | None:
    if not pr:
        return None
    out = git(repo, "log", ref, "--format=%H", "-1", "--fixed-strings", f"--grep=(#{pr})", check=False).strip()
    return out or None


def run_steps(repo: Path, sha: str, timeout: int) -> tuple[str | None, list[str]]:
    """Run the contract steps at SHA; returns (first failing step name or None, every failing step name)."""
    with tempfile.TemporaryDirectory(prefix="pc-replay-") as tmp:
        wt = Path(tmp) / "wt"
        git(repo, "worktree", "add", "--detach", "-q", str(wt), sha)
        try:
            steps = contract_steps((wt / WORKFLOW).read_text())
            failed = []
            for name, script, env in steps:
                try:
                    rc = subprocess.run(["bash", "-eo", "pipefail", "-c", script], cwd=wt, capture_output=True,
                                        timeout=timeout, env={**os.environ, **env}).returncode
                except subprocess.TimeoutExpired:
                    rc = 124
                if rc != 0:
                    failed.append(name)
            return (failed[0] if failed else None), failed
        finally:
            git(repo, "worktree", "remove", "--force", str(wt), check=False)


def judge(culprit_failed: list[str], parent_failed: list[str]) -> tuple[str, list[str]]:
    new = [s for s in culprit_failed if s not in parent_failed]
    return ("caught" if new else "not_caught"), new


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--now", required=True)
    ap.add_argument("--repo", default=".")
    ap.add_argument("--ref", default="origin/feat-cmux-next")
    ap.add_argument("--step-timeout", type=int, default=300)
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    repo = Path(a.repo).resolve()
    now = json.loads(Path(a.now).read_text())
    results, seen = [], {}
    for row in rows_for_check(now):
        pr = row.get("culprit_pr")
        res = {"fix_pr": row.get("pr"), "culprit_pr": pr, "date": row.get("date")}
        sha = culprit_commit(repo, pr, a.ref)
        if not sha:
            res["verdict"] = "no_commit"
        elif sha in seen:
            res.update(seen[sha])
        else:
            _, at_culprit = run_steps(repo, sha, a.step_timeout)
            _, at_parent = run_steps(repo, sha + "^", a.step_timeout)
            verdict, new = judge(at_culprit, at_parent)
            seen[sha] = {"culprit_sha": sha[:12], "verdict": verdict, "new_failures": new}
            res.update(seen[sha])
        results.append(res)
        print(json.dumps(res), file=sys.stderr)
    counts = {}
    for r in results:
        counts[r["verdict"]] = counts.get(r["verdict"], 0) + 1
    if a.json:
        print(json.dumps({"rows": results, "counts": counts}, indent=1))
    else:
        for r in results:
            print(f"{r.get('date','')[:16]}  fix #{r['fix_pr']}  culprit #{r['culprit_pr']}  {r['verdict']}"
                  f"  {'; '.join(r.get('new_failures') or [])}")
        print("counts:", counts)
    return 0


if __name__ == "__main__":
    sys.exit(main())
