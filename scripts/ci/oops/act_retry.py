"""act_retry: class a (infra) of ci-oops. A red that is the machine's, not the code's, is re-run on a fresh runner.

Runner died, OOM kill, network, a runner's setup refusal, a cache or download miss, a Blacksmith or pool stall: the job
is re-run (POST .../actions/jobs/ID/rerun for one job, .../runs/ID/rerun-failed-jobs when every failed job of the run
is infra or several are), never left red, waking no one, counted by its CI_OOPS line. A re-run takes a fresh runner of
the job's label; cmux's pickers (pr_runner_pool.py, the owned-pool rescue) move attempt 2 and later down the
RUNNER_POOLS ladder themselves, so this actor does not pick a label.

Guards, each read again from GitHub just before the re-run (the owned-pool rescue, the stale-runs janitor or a person
may have acted since the red):
- the run is finished and still at the attempt that went red (a newer attempt: someone re-ran it, `skipped`);
- the pull request's head is still the run's head (a newer push makes this run moot, `skipped`); for a push run, the
  branch's head is still the run's head. A newer push run tests a superset, and on a workflow whose group keys the
  branch (skills-tests-refs/heads/main) the old run's re-run takes the group's one pending slot and GitHub drops the
  newest run for it (hq 2026-12-04: the re-run of main run 47399454635 dropped run 47404679191, `skipped` now);
- the run is no nightly, DEV, promote, release, TestFlight, App Store, notarize or publish build (PROTECTED: those are
  re-run by their owners, `blocking`; 1e's panic.json also keeps them red before any actor runs);
- attempts: the red attempt is below MAX_ATTEMPTS (or the rule's own `retries` + 1, for an OOM a bigger rung should
  take); past it the outcome is `gave_up` and the job stays red as today, with its CI_OOPS line saying why;
- stale merge: a pull_request rerun replays the merge commit GitHub built when the run was created. When
  tools/fleet-reconcilers/stale_replay.why says the base moved past it (more than REPLAY_BEHIND commits, or a CI path
  changed), the rerun is not sent (`skipped`): it would fail the same way on a base that already has the fix. The note
  names the pinned base merge instead. A runner-hook red from before the job's first step (BEFORE_CODE_RULES) ran no
  code of the merge, so it is re-run whatever the base did. 2026-11-29: cmux runs 46283516056 (attempts 2, 3), 46277253096 and 46271480741
  (attempt 2) were re-run by this actor on merges older than cmux#67963's 15:41Z transfer_cli fix and failed again.
  Leo (machines/costs-watch.json): "ok well clearly we need to always be able to watch and identify these and be abel
  to more easily identify these in the future"
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "fleet-reconcilers"))
try:
    import stale_replay  # noqa: E402  (the one decision every rerun path reads)
except ImportError:  # a checkout without it: no stale-merge guard, as before
    stale_replay = None

MAX_ATTEMPTS = 3  # attempts 1 and 2 are re-run; a red attempt 3 stays red (gave_up)
PROTECTED = re.compile(r"nightly|\bdev build|promot|release|testflight|app ?store|notari[sz]|publish", re.IGNORECASE)


def gh(method: str, path: str, runner=subprocess.run):
    got = runner(["gh", "api", "-X", method, path], capture_output=True, text=True, timeout=120)
    if got.returncode != 0:
        raise RuntimeError(f"gh api {method} {path}: {(got.stderr or got.stdout).strip()[:300]}")
    return json.loads(got.stdout) if got.stdout.strip() else {}


# A job refused before it started because its label is one this repository cannot run: GitHub's hosted runners on a
# private repository whose Actions billing is refused ("recent account payments have failed"), as hq's RUNNER_POOLS
# named about 11:40-12:21Z on 2026-11-19 (hq#14387 run 44517256143, hq#14433 run 44520476170). A re-run evaluates
# runs-on again with the variables as they are then, so while RUNNER_POOLS still names a hosted label the re-run would
# be refused the same way: the red waits (pending, the sweep asks again next pass) until the pool writer fixes the
# variable. CI_OOPS_RUNNER_POOLS is the workflow's own vars.RUNNER_POOLS, for CI_OOPS_POOLS_REPO (its repository).
HOSTED_LABEL = re.compile(r"^(?:ubuntu|macos|windows)-(?:latest|\d[\w.-]*)$")
DEAD_LABEL_NOTE = "its runner label cannot run here yet"


def dead_label(ctx: dict, env=None) -> str:
    """Why a re-run now would be refused like the red (a hosted label still in RUNNER_POOLS), else ""."""
    env = os.environ if env is None else env
    labels = [str(x) for x in ctx.get("labels") or []]
    hosted = [x for x in labels if HOSTED_LABEL.match(x)]
    if not hosted or ctx.get("repo") != env.get("CI_OOPS_POOLS_REPO"):
        return ""
    try:
        pools = json.loads(env.get("CI_OOPS_RUNNER_POOLS") or "{}")
    except ValueError:
        return ""
    values = [v for v in (pools.values() if isinstance(pools, dict) else []) if isinstance(v, str)]
    still = sorted({v for v in values if HOSTED_LABEL.match(v)})
    if not still:
        return ""
    return f"{DEAD_LABEL_NOTE}: the job ran on {hosted[0]} and RUNNER_POOLS still names {', '.join(still)}"


def plan(verdict: dict, ctx: dict, run: dict, pr_head: str | None,
         branch_head: str | None = None) -> tuple[str, str, str | None]:
    """(outcome, note, endpoint) for this red: the endpoint is the re-run POST path, or None when no re-run is due."""
    repo, run_id = ctx.get("repo"), ctx.get("run_id")
    attempt = int(ctx.get("run_attempt") or 1)
    name = " ".join(str(x or "") for x in (ctx.get("workflow"), ctx.get("workflow_path"), run.get("name"), run.get("path")))
    if PROTECTED.search(name):
        return "blocking", f"protected workflow ({name.strip()[:80]}): its owner re-runs it", None
    if run.get("status") not in (None, "completed"):
        return "skipped", f"run is {run.get('status')}: someone re-ran it already", None
    now_attempt = int(run.get("run_attempt") or attempt)
    if now_attempt > attempt:
        return "skipped", f"run is at attempt {now_attempt} already (red was attempt {attempt})", None
    head = ctx.get("head_sha")
    if pr_head and head and pr_head != head:
        return "skipped", f"PR head moved to {pr_head[:10]}: this run is superseded", None
    if branch_head and head and branch_head != head:
        return "skipped", (f"{run.get('head_branch')} moved to {branch_head[:10]}: a newer push run covers this one, "
                           "and a re-run would take its pending slot"), None
    cap = MAX_ATTEMPTS
    if isinstance(verdict.get("retries"), int):
        cap = min(cap, verdict["retries"] + 1)
    if attempt >= cap:
        return "gave_up", f"attempt {attempt} is the last this rule earns ({cap}): stays red", None
    dead = dead_label(ctx)
    if dead:
        return "skipped", dead, None  # pending: the sweep asks again next pass, once the pool is fixed
    jobs = [j for j in (ctx.get("class_jobs") or [ctx.get("job_id")]) if j]
    if not jobs:
        return "gave_up", "no job id to re-run", None
    if ctx.get("all_failed") is True:
        # every failed job of the run is infra: one call re-runs them (and the jobs that need them)
        return "retried", f"re-ran the failed jobs of attempt {attempt}", f"repos/{repo}/actions/runs/{run_id}/rerun-failed-jobs"
    # some failed job is another class (a panic: signing, migration, security): re-run only the infra jobs, by id
    return "retried", f"re-ran {len(jobs)} infra job(s) of attempt {attempt} by id", [
        f"repos/{repo}/actions/jobs/{j}/rerun" for j in jobs]


STALE_NOTE = "stale merge"
# BEFORE_CODE_WHY: the runner hook's own reds from before the job's first step (no machine by the placement deadline,
# the step source not ready, the lease refused for an env skew). No code of the merge ran, so the merge cannot be the
# red and the stale-merge guard does not apply: the rerun is the run that never happened. cmux run 49073328830 job
# 150951702652 (cmux#82060, 05:51Z 2026-12-13): the hook logged "no machine took the job within 274 s ... re-run as
# infra", this actor skipped it as a stale merge (feat-cmux-next had changed scripts/ci/post_merge_batch.py), nobody
# ran the update-branch the note named, and the check sat red about 80 min until a person re-ran it.
BEFORE_CODE_RULES = frozenset({"infra.runner_hook_no_machine", "infra.runner_hook_source_not_ready",
                               "infra.runner_hook_env_not_allowlisted"})


def stale_merge(run: dict, repo: str, runner=subprocess.run) -> str:
    """stale_replay.why for RUN over gh: "" when a rerun may go ahead (also on any read that fails)."""
    if stale_replay is None or run.get("event") not in stale_replay.PR_EVENTS:
        return ""

    def base_then(ref: str, at: str) -> str | None:
        rows = gh("GET", f"repos/{repo}/commits?sha={ref}&until={at}&per_page=1", runner)
        return rows[0].get("sha") if isinstance(rows, list) and rows and isinstance(rows[0], dict) else None

    def compare(old: str, ref: str) -> dict:
        path = f"repos/{repo}/compare/{old}...{ref}?per_page=1"
        return stale_replay.compare_for_replay(lambda page: gh("GET", f"{path}&page={page}", runner))

    try:
        return stale_replay.why(run, base_then, compare)
    except Exception:  # noqa: BLE001 - a guard that cannot read never blocks a rerun
        return ""


def act(verdict: dict, ctx: dict, dry_run: bool, runner=subprocess.run) -> dict:
    repo, run_id = ctx.get("repo"), ctx.get("run_id")
    if not repo or not run_id:
        return {"outcome": "gave_up", "note": "no repo or run_id in ctx"}
    try:
        run = gh("GET", f"repos/{repo}/actions/runs/{run_id}", runner)
        pr_head = None
        if ctx.get("pr"):
            pr_head = (gh("GET", f"repos/{repo}/pulls/{ctx['pr']}", runner).get("head") or {}).get("sha")
    except RuntimeError as err:
        return {"outcome": "gave_up", "note": f"unread: {err}"[:300]}
    branch_head = None
    if not ctx.get("pr") and run.get("event") == "push" and run.get("head_branch"):
        try:  # an unread branch never blocks the re-run, as before this guard
            branch = gh("GET", f"repos/{repo}/branches/{run['head_branch']}", runner)
            branch_head = (branch.get("commit") or {}).get("sha")
        except RuntimeError:
            pass
    outcome, note, endpoint = plan(verdict, ctx, run, pr_head, branch_head)
    if endpoint is None:
        got = {"outcome": outcome, "note": note}
        if note.startswith(DEAD_LABEL_NOTE):
            got["pending"] = True
        return got
    stale = "" if verdict.get("rule") in BEFORE_CODE_RULES else stale_merge(run, repo, runner)
    if stale:
        pr = ctx.get("pr")
        step = f"`gh pr update-branch {pr} -R {repo}` (pinned to its head) gets a fresh merge" if pr else "a new head"
        return {"outcome": "skipped", "note": f"{STALE_NOTE}: {stale}; not re-run, {step}"[:300]}
    endpoints = endpoint if isinstance(endpoint, list) else [endpoint]
    if dry_run:
        return {"outcome": "retried", "note": "dry run: would POST " + ", ".join(endpoints), "dry_run": True}
    done = []
    for path in endpoints:
        try:
            gh("POST", path, runner)
            done.append(path)
        except RuntimeError as err:
            # a second job's re-run is refused while the first one's runs (GitHub: one re-run per run at a time)
            if not done:
                return {"outcome": "gave_up", "note": f"re-run refused: {err}"[:300]}
            return {"outcome": outcome, "note": f"{note}; {len(endpoints) - len(done)} left (refused: {err})"[:300],
                    "next_attempt": int(ctx.get("run_attempt") or 1) + 1}
    return {"outcome": outcome, "note": note, "next_attempt": int(ctx.get("run_attempt") or 1) + 1}
