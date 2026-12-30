#!/usr/bin/env python3
"""Move a stalled acpmux fleet channel without a person.

Every Linux host's `acpmux-update.timer` installs what
https://files.cmux.com/cmux-tui/channels/feat-cmux-next.json names, every 15 minutes. Only a
`cmux-tui-artifacts.yml` run's point-feat-channel job moves that file, so when a run dies (pool
runner exit 143, a flaky daemon test) the channel holds its last build until someone reruns it
(2026-11-24/25: a304d6a4 for 13 h while about 600 commits landed; docs/handbook in cmuxterm-hq,
channel-stops-following-its-branch.md).

Each tick (cmux-tui-channel-heal.yml, every 15 minutes) this reads the channel's commit, measures
how old the oldest feat-cmux-next first-parent commit it lacks is, and when that passes the bound
and no artifacts run on feat-cmux-next is queued or running (past HEAL_STARVE_MIN of lag only a workflow_dispatch
run counts: push runs are always in flight), it takes one action:

  rerun     the newest failed run's failed jobs (it reuses that run's build), when that run is
            recent and has attempts left;
  dispatch  otherwise, a workflow_dispatch of cmux-tui-artifacts.yml on feat-cmux-next, which
            points the channel since cmux#55368.

The point job stays the only writer: it moves forward only, to a daemon-tested tree, so a rerun or
dispatch can never move the channel back. One action a tick, and none while a run is in flight,
so ticks never stack runs.

A rerun or a dispatch cannot fix a red that the merged code causes (a test that fails on every
run). From 2026-11-25 21:43Z to 2026-11-26 21:26Z every feat-cmux-next run failed the daemon tests
(full disk, then a compile error, then 36 settings rows missing from published-keys.txt) and this
job stayed green every tick for about 24 h. So after it acts, once the lag passes HEAL_ALARM_MIN
(default 180) the job prints an ::error naming the lag and the newest failed run and exits 1: the
scheduled run goes red, which is the alarm that the channel needs a fix, not another rerun.
When the newest failed run failed a build leg on a Rust compile error (cmux_tui_tree_handoff.compile_error_failure),
the tick holds: no rerun and no dispatch, since both build the same source and fail the same way.

CLOUD_MACHINE (cmux_tui_channel_heal.py --cloud-machine; the workflow's second step): the Cloud machine channel
(files.cmux.com/cmux-tui/channels/cloud-machine.json) is moved only by cmux-machine-channel.yml's point jobs, on push
or a healer dispatch, and nothing reran a failed build: 2026-11-28 the kernel OOM-killed the acpmux rustc on both legs of runs 46151055654
and 46154021183 and the channel held f3ac175f for about 3 h (cmuxterm-hq goals/fix-running-cloud-channel.md, bound
60 min; cmux#64759, cmux#64901). That workflow pushes on nearly every merge and now also accepts a healer
workflow_dispatch, so this mode waits for its own dispatch while push runs continue in flight. When the oldest missing cmux-tui/ change
on the branch is over CLOUD_LAG_MIN (25) minutes old, it takes the newest completed run that ran long enough to have
built (CLOUD_MIN_RUN_MIN, 8 minutes: a run whose plan a newer push replaced ends in seconds, and those are routine),
reads its jobs once, and reruns its failed jobs when a build-machine-channel job failed and it has attempts left.
None while a rerun (attempt > 1) is in flight, so reruns never stack. The point stays forward-only, so a rerun of
an older commit never moves the channel back. Two GitHub reads a tick at most.

MAC_LIVE: the same tick also reads files.cmux.com/cmux-tui/channels/mac-live.json, the signed file the NIGHTLY's live
update and `cmux app try` read (cmux-tui-artifacts.yml's point-mac-live-channel job moves it, after publish and a wait
for the Screen Sharing helper). Nothing watched it: on 2026-12-01 it named dc3cf1be (committed 08:03Z) at 10:30Z, over
two hours behind a branch landing several commits a minute, while a merged composer change waited for a tryable build
(Leo: "we defo need to just merge that tbh and get a dev build (aka a tryable build with that change) asap"). The
tick acts on the larger of the two lags, so a Mac live file stuck behind a moving acpmux channel (its job failed or
timed out) dispatches too, and past MAC_LIVE_ALARM_MIN (default 180) it prints its own ::error and the run goes red.

Usage: cmux_tui_channel_heal.py [--dry-run] [--cloud-machine | --lag-alarm]
Env: GH_TOKEN (actions: write), GITHUB_REPOSITORY, CHANNEL_URL, BRANCH (default feat-cmux-next),
     HEAL_LAG_MIN (default 45), HEAL_RERUN_MAX_AGE_H (default 6), HEAL_MAX_ATTEMPT (default 3),
     HEAL_STARVE_MIN (default 120: past it only an in-flight dispatch holds a tick),
     HEAL_ALARM_MIN (default 180; 0 turns the alarm off), MAC_LIVE_URL, MAC_LIVE_ALARM_MIN (default 180; 0 off).
"""

from __future__ import annotations

import base64
import calendar
import concurrent.futures
import json
import os
import subprocess
import sys
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
from cmux_tui_tree_handoff import compile_error_failure  # noqa: E402

_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)

WORKFLOW = "cmux-tui-artifacts.yml"


MAC_LIVE_URL = "https://files.cmux.com/cmux-tui/channels/mac-live.json"
CLOUD_WORKFLOW = "cmux-machine-channel.yml"
CLOUD_CHANNEL_URL = "https://files.cmux.com/cmux-tui/channels/cloud-machine.json"
# The Cloud channel's lag is the NOW metric's (cmuxterm-hq tools/fleet-reconcilers/now_deploy_lag.py, cloud-channel):
# changes under cmux-tui/ only, since a merge that changes no build input moves no channel. The runs read takes 100
# (one call): pushes come about once a minute, and a failed 15-minute build ends behind the 20 or so started since.
CLOUD_LAG_PATHS = ("cmux-tui/",)
IN_FLIGHT = ("queued", "in_progress", "waiting", "pending", "requested")


@dataclass
class Run:
    id: int
    status: str
    conclusion: str | None
    attempt: int
    created: float  # unix seconds
    minutes: float = 0.0  # run_started_at to updated_at: how long the attempt ran
    event: str = "push"  # push or workflow_dispatch: a healer dispatch stays in flight until its point job runs
    started: float | None = None  # run_started_at: this attempt's start (a re-run keeps created_at, not this)


def _ts(value: str | None) -> float | None:
    return calendar.timegm(time.strptime(value, "%Y-%m-%dT%H:%M:%SZ")) if value else None


def parse_runs(payload: dict) -> list[Run]:
    runs = []
    for r in payload.get("workflow_runs", []):
        created = _ts(r["created_at"])
        started, updated = _ts(r.get("run_started_at")) or created, _ts(r.get("updated_at"))
        minutes = (updated - started) / 60 if updated is not None else 0.0
        runs.append(Run(int(r["id"]), r["status"], r.get("conclusion"), int(r.get("run_attempt") or 1), created,
                        minutes, r.get("event") or "push", started))
    return runs


def cloud_candidate(lag_min: float | None, runs: list[Run], now: float, *, lag_bound: float = 25,
                    min_run_min: float = 8, rerun_max_age_h: float = 6,
                    max_attempt: int = 2) -> tuple[str, int | None, str]:
    """The Cloud machine channel's first step: (fresh | waiting | candidate | none, run_id, why). A candidate is the
    run whose jobs to read (build_failed decides rerun versus a fresh dispatch)."""
    if lag_min is not None and lag_min < lag_bound:
        return "fresh", None, f"oldest missing cmux-tui/ change {lag_min:.0f} min old (bound {lag_bound:.0f})"
    lag_txt = "unknown" if lag_min is None else f"{lag_min:.0f} min"
    for r in runs:
        if r.status in IN_FLIGHT and (r.attempt > 1 or r.event == "workflow_dispatch"):
            return "waiting", r.id, f"lag {lag_txt}; run {r.id} ({r.event}, attempt {r.attempt}) is {r.status}"
    for r in runs:  # newest first
        if r.status != "completed" or r.minutes < min_run_min or now - r.created >= rerun_max_age_h * 3600:
            continue
        if r.conclusion in ("failure", "cancelled") and r.attempt < max_attempt:
            return "candidate", r.id, f"lag {lag_txt}; newest built run {r.id} ended {r.conclusion}"
        return "none", r.id, f"lag {lag_txt}; newest built run {r.id} ended {r.conclusion} (attempt {r.attempt})"
    return "none", None, f"lag {lag_txt}; no recent run that built"


def build_failed(jobs: dict) -> list[str]:
    """The failed build-machine-channel jobs of a run's latest attempt (a cancelled one counts: a newer push's
    pending job replaced it). A failed twin, point or roll alone is not rerun: it waits on another run's build."""
    return [j.get("name", "") for j in jobs.get("jobs", [])
            if j.get("name", "").startswith("build-machine-channel") and j.get("conclusion") == "failure"]


def cloud_recovery_action(candidate_action: str, failed_jobs: list[str]) -> str:
    """Choose rerun for failed build legs, or dispatch a fresh build when cancellation left no leg to rerun."""
    if candidate_action != "candidate":
        return candidate_action
    return "rerun" if failed_jobs else "dispatch"


DAEMON_RED_READS = 3  # cancelled runs read for a red daemon-tests job per tick (one jobs page each)


def decide(lag_min: float | None, runs: list[Run], now: float, *, lag_bound: float = 45,
           rerun_max_age_h: float = 6, max_attempt: int = 3, starve_min: float = 120,
           dispatch_bound_min: float = 90,
           compile_red: Callable[[int], bool] = lambda run_id: False,
           daemon_red: Callable[[int], bool] = lambda run_id: False,
           doomed: Callable[[int], str | None] = lambda run_id: None) -> tuple[str, int | None, str]:
    """Return (action, run_id, why). action is fresh, waiting, hold, rerun or dispatch.

    hold: the newest completed run failed a build leg on a Rust compile error (compile_red). A rerun builds the same
    source and a dispatch builds the same tip, so both fail the same way; the next landing's push builds a new tree.
    11-27 14Z..11-28 11Z this job's reruns were 2,942 of the 6,934 re-run runner-min of cmux-tui artifacts in the
    timing feed (40 sampled reruns, 2 green): the alarm below is the signal, not another build."""
    if lag_min is not None and lag_min < lag_bound:
        return "fresh", None, f"oldest missing commit {lag_min:.0f} min old (bound {lag_bound:.0f})"
    lag_txt = "unknown" if lag_min is None else f"{lag_min:.0f} min"
    # STRANDED DAEMON TESTS: a run whose `cmux_next_ daemon tests` job failed or timed out ends "cancelled" (its
    # sibling jobs are cancelled with it), not "failure", and every later run of the other trees already deferred to
    # it while it ran. 2026-12-16 10:31Z-11:43Z run 49775095675 (tree 82d245cbff2b, #85577) timed out at 65 min, the
    # channel stayed on 841ebf74 for 2 h while queued push runs held every tick at "waiting", and only a hand
    # `gh run rerun --failed` at 12:04Z moved it (it passed, the channel moved at 12:2xZ). The heal only reran a
    # newest-completed "failure", so a cancelled run with a red daemon-tests job was never a candidate. Such a run
    # is rerun whatever is in flight: its tree is already published, a rerun reuses it, and the point is forward-only.
    reads = 0
    for r in runs:
        if r.status != "completed" or r.conclusion != "cancelled":
            continue
        if r.attempt >= max_attempt or now - r.created >= rerun_max_age_h * 3600 or reads >= DAEMON_RED_READS:
            continue
        reads += 1
        if daemon_red(r.id):
            return "rerun", r.id, (f"lag {lag_txt}; cancelled run {r.id} (attempt {r.attempt}) has a failed or timed-out "
                                   "daemon-tests job, so its published tree has no marker")
    # STARVED: feat-cmux-next pushes land about once a minute and each starts a run, so some push run is always
    # queued or running and "waiting" alone never let this job act. 2026-11-29 10Z-21Z almost no tree published
    # (windowed builds replaced in the one feat-push group, musl red from the #65619 chunks/c/ asset) while every
    # tick said waiting. Past starve_min of lag, push runs no longer hold the tick; only an in-flight dispatch
    # does (this job's own, or cmux-tui-tree-request.yml's), which builds in its own per-run group and cannot be
    # replaced by a newer window, so ticks still never stack dispatches.
    starved = lag_min is None or lag_min > starve_min
    # DOOMED DISPATCH: a starved tick still waited on an in-flight dispatch however it was going. 2026-12-08
    # 13:53Z-15:19Z every tick said "waiting" on dispatch 48079768384 while its cmux_next_ daemon tests had already
    # failed at 14:19Z (runner disk under the floor), so the channel sat 3.3 h behind with nothing to rerun until the
    # run's slow publish jobs ended. A starved tick now passes a dispatch whose required job already failed (doomed)
    # or whose attempt has run past dispatch_bound_min: neither can move the channel, so it holds no tick.
    passed: list[str] = []
    for r in runs:
        if r.status not in IN_FLIGHT or (starved and r.event != "workflow_dispatch"):
            continue
        if starved:
            ran_min = (now - (r.started or r.created)) / 60
            why_not = doomed(r.id) or (f"its attempt has run {ran_min:.0f} min (bound {dispatch_bound_min:.0f})"
                                       if ran_min > dispatch_bound_min else None)
            if why_not:
                passed.append(f"in-flight dispatch {r.id} no longer holds the tick: {why_not}")
                continue
        return "waiting", r.id, f"lag {lag_txt}; run {r.id} ({r.event}) is {r.status}"
    if passed:
        lag_txt = f"{lag_txt}; " + "; ".join(passed)
    for r in runs:  # newest first, as the API lists them
        if r.status != "completed":
            continue
        if r.conclusion == "failure" and compile_red(r.id):
            return "hold", r.id, f"lag {lag_txt}; newest failed run {r.id} failed a build leg on a Rust compile error"
        if r.conclusion == "failure" and r.attempt < max_attempt and now - r.created < rerun_max_age_h * 3600:
            return "rerun", r.id, f"lag {lag_txt}; newest failed run {r.id} (attempt {r.attempt})"
        break
    return "dispatch", None, f"lag {lag_txt}; no recent failed run to rerun"


def alarm(lag_min: float | None, runs: list[Run], alarm_min: float) -> str | None:
    """The ::error line when the channel has lagged past ALARM_MIN minutes, else None (also when the lag is unknown
    or the alarm is off). It names the newest completed failed run, whose log holds the red to fix."""
    if alarm_min <= 0 or lag_min is None or lag_min < alarm_min:
        return None
    failed = next((r for r in runs if r.status == "completed" and r.conclusion == "failure"), None)
    where = f"; newest failed run {failed.id} (attempt {failed.attempt})" if failed else ""
    return (f"::error title=feat-cmux-next channel stalled::the channel lacks commits up to {lag_min / 60:.1f} h old "
            f"(alarm at {alarm_min / 60:.1f} h){where}. A rerun does not fix a red the merged code causes: read that "
            f"run's failed job and fix base.")


def worst_lag(*lags: float | None) -> float | None:
    """The largest known lag: the tick acts for whichever channel is furthest behind. None only when none is known
    (an unread Mac live file never hides the acpmux channel's own lag)."""
    known = [lag for lag in lags if lag is not None]
    return max(known) if known else None


def mac_live_alarm(lag_min: float | None, runs: list[Run], alarm_min: float) -> str | None:
    """The Mac live file's own ::error past ALARM_MIN minutes: `cmux app try` and the NIGHTLY's live update read it."""
    line = alarm(lag_min, runs, alarm_min)
    if not line:
        return None
    return line.replace("feat-cmux-next channel stalled", "Mac live channel stalled").replace(
        "the channel lacks", "cmux-tui/channels/mac-live.json lacks")


HERE = os.path.dirname(os.path.abspath(__file__))


class GhError(RuntimeError):
    pass


def gh(method: str, path: str, body: dict | None = None) -> dict:
    """`gh api` through scripts/ci/gh_budget_wait.sh, so a spent github.token budget is waited out (within
    the job's 5 minutes) instead of failing the tick. 2026-11-25 20:43Z and 21:29Z: the runs read exited 1
    and the tick died on a bare CalledProcessError, gh's own stderr captured and never printed."""
    wrapper = os.path.join(HERE, "gh_budget_wait.sh")
    args = (["bash", wrapper] if os.path.isfile(wrapper) else ["gh"]) + ["api", "-X", method, path]
    if body is not None:
        args += ["--input", "-"]
    env = dict(os.environ)
    env.setdefault("GH_BUDGET_WAIT_MAX_SECONDS", "150")
    proc = subprocess.run(args, input=json.dumps(body) if body is not None else None, text=True,
                          capture_output=True, env=env)
    if proc.returncode != 0:
        said = " | ".join((proc.stderr or proc.stdout or "").strip().splitlines()[-4:]) or "no output"
        raise GhError(f"gh api -X {method} {path} exited {proc.returncode}: {said}")
    return json.loads(proc.stdout) if proc.stdout.strip() else {}


def channel_commit(url: str) -> str:
    # files.cmux.com (Cloudflare) answers urllib's default User-Agent with 403, error code 1010.
    req = urllib.request.Request(f"{url}?heal={int(time.time())}", headers={"User-Agent": "cmux-ci/cmux-tui-channel-heal"})
    _, raw, _ = _HTTP_POOL.request(req, 20, follow_redirects=True, raise_errors=True)
    doc = json.loads(raw)
    # cloud-machine.json is signed: {"payload": base64 of the JSON that names the commit, "signature": ...}.
    if isinstance(doc.get("payload"), str) and "commit" not in doc:
        doc = json.loads(base64.b64decode(doc["payload"]))
    return str(doc.get("commit") or "")


def lag_minutes(commit: str, branch: str, now: float, paths: tuple[str, ...] = ()) -> float | None:
    """Age in minutes of the oldest first-parent commit on origin/BRANCH that COMMIT lacks (touching PATHS, when
    given). 0 when nothing is missing; None when git cannot tell (commit not in the fetched history)."""
    ok = subprocess.run(["git", "cat-file", "-e", f"{commit}^{{commit}}"], capture_output=True)
    if not commit or ok.returncode != 0:
        return None
    out = subprocess.run(["git", "log", "--first-parent", "--format=%ct", f"{commit}..origin/{branch}",
                          *(["--", *paths] if paths else [])],
                         text=True, capture_output=True, check=True).stdout.split()
    if not out:
        return 0.0
    return (now - int(out[-1])) / 60


def failed_on_compile_error(repo: str, run_id: int) -> bool:
    """Whether the run's latest attempt failed a build leg on a Rust compile error (one job page, one log per failed
    build leg). A read error answers False, so the heal acts as before."""
    try:
        jobs = gh("GET", f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100").get("jobs") or []
    except GhError:
        return False

    def log_of(job: dict) -> str | None:
        wrapper = os.path.join(HERE, "gh_budget_wait.sh")
        args = (["bash", wrapper] if os.path.isfile(wrapper) else ["gh"]) + ["api", f"repos/{repo}/actions/jobs/{job['id']}/logs"]
        proc = subprocess.run(args, capture_output=True, text=True)
        return proc.stdout if proc.returncode == 0 else None

    return compile_error_failure(jobs, log_of)


def daemon_tests_red(repo: str, run_id: int) -> bool:
    """Whether the run's latest attempt has a `cmux_next_ daemon tests` job that failed or timed out (one jobs page).
    A read error answers False, so the heal acts as before."""
    try:
        jobs = gh("GET", f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100").get("jobs") or []
    except GhError:
        return False
    return any(str(j.get("name", "")).startswith("cmux_next_ daemon tests")
               and j.get("conclusion") in ("failure", "timed_out") for j in jobs)


REQUIRED_JOB_PREFIXES = ("cmux_next_ daemon tests", "build / build ", "build-linux / build ")


def required_job_failed(jobs: dict) -> str | None:
    """The first required job (daemon tests or a build leg) of a run's latest attempt that already failed, named."""
    for j in jobs.get("jobs", []):
        name = j.get("name", "")
        if name.startswith(REQUIRED_JOB_PREFIXES) and j.get("conclusion") == "failure":
            return f"its job '{name}' already failed"
    return None


def cloud_main(dry: bool) -> int:
    repo = os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux")
    branch = os.environ.get("BRANCH", "feat-cmux-next")
    now = time.time()
    channel_url = os.environ.get("CLOUD_CHANNEL_URL", CLOUD_CHANNEL_URL)

    def _read_cloud_lag() -> tuple[str, float | None]:
        commit = channel_commit(channel_url)
        return commit, lag_minutes(commit, branch, now, CLOUD_LAG_PATHS)

    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        chan_fut = pool.submit(_read_cloud_lag)
        runs_fut = pool.submit(gh, "GET", f"repos/{repo}/actions/workflows/{CLOUD_WORKFLOW}/runs?branch={branch}&per_page=100")
        commit, lag = chan_fut.result()
        runs = parse_runs(runs_fut.result())
    action, run_id, why = cloud_candidate(lag, runs, now,
                                          lag_bound=float(os.environ.get("CLOUD_LAG_MIN", "25")),
                                          min_run_min=float(os.environ.get("CLOUD_MIN_RUN_MIN", "8")),
                                          max_attempt=int(os.environ.get("CLOUD_MAX_ATTEMPT", "2")))
    line = alarm(lag, runs, float(os.environ.get("CLOUD_ALARM_MIN", "120")))
    if line:
        line = line.replace("feat-cmux-next channel stalled", "Cloud machine channel stalled")
    if action == "candidate":
        failed = build_failed(gh("GET", f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100"))
        if failed:
            why += f"; failed builds: {', '.join(failed)}"
        action = cloud_recovery_action(action, failed)
        if action == "dispatch":
            why += "; no build-machine-channel job failed, dispatching a fresh build"
    print(f"cloud-channel-heal: channel {commit[:12] or '?'} action={action} {why}")
    if action == "rerun" and not dry:
        gh("POST", f"repos/{repo}/actions/runs/{run_id}/rerun-failed-jobs")
        print(f"cloud-channel-heal: reran the failed jobs of https://github.com/{repo}/actions/runs/{run_id}")
    elif action == "dispatch" and not dry:
        gh("POST", f"repos/{repo}/actions/workflows/{CLOUD_WORKFLOW}/dispatches", {"ref": branch})
        print(f"cloud-channel-heal: dispatched {CLOUD_WORKFLOW} on {branch}")
    if line:
        print(line)
        return 0 if dry else 1
    return 0


# What holds each channel, named in its alarm. 2026-12-08 11:34Z to 2026-12-10: feat-cmux-next.json sat on 50f274197
# for 46 h while 208 commits landed and trees kept publishing: the point job moves only to a daemon-tested tree, no
# tree passed the daemon tests (on 12-10 every run's failed to compile loopback_forward_tests.rs), and the heal ticks
# held on the GITHUB_TOKEN floor and stayed green.
LAG_ALARM_HINTS = {
    "acpmux": ("; the point job moves only to a published, daemon-tested tree: read the newest run's cmux_next_ daemon "
               "tests and build legs (a red there on every run is a base red to fix, not a rerun)"),
    "Cloud machine": "; newer builds exist: read the point job of the newest cmux-machine-channel run, rerun it or dispatch",
}
# A channel without its own hint still names the next step (cmux#78707's alarm text).
LAG_ALARM_DEFAULT_HINT = "; read the point job of the newest run, rerun it or dispatch"


def lag_alarm_lines(lags: dict[str, float | None], bounds: dict[str, float]) -> list[str]:
    """The ::error lines for channels whose oldest missing change is older than their bound, and a ::warning for a
    channel whose lag could not be read. lags and bounds are keyed by channel name."""
    out = []
    for name, lag in lags.items():
        bound = bounds[name]
        if bound <= 0:
            continue
        if lag is None:
            out.append(f"::warning title={name} channel lag unknown::the channel's commit is not in the fetched history")
        elif lag >= bound:
            out.append(f"::error title={name} channel behind::the {name} channel lacks a change {lag / 60:.1f} h old "
                       f"(alarm at {bound / 60:.1f} h){LAG_ALARM_HINTS.get(name, LAG_ALARM_DEFAULT_HINT)}")
    return out


def lag_alarm_main() -> int:
    """--lag-alarm: the detector that needs no GitHub call. It reads the channel files (files.cmux.com) and the checkout's
    git history only, so it still speaks when the heal step is held by the GITHUB_TOKEN floor (2026-12-09: the shared
    hour was spent, ticks 17:27 to 18:02Z held with 0 of 5000 left, success-green, while the Cloud machine channel sat
    behind newer cmux-tui builds for about 2 h and the cloud image roll planned 'stays' on every tick). Exits 1 with an
    ::error past CLOUD_ALARM_MIN (default 90, cmux-tui/ changes only) or HEAL_ALARM_MIN (default 180) of lag."""
    branch = os.environ.get("BRANCH", "feat-cmux-next")
    now = time.time()
    channels = (
        ("Cloud machine", os.environ.get("CLOUD_CHANNEL_URL", CLOUD_CHANNEL_URL), CLOUD_LAG_PATHS),
        ("acpmux", os.environ.get("CHANNEL_URL", f"https://files.cmux.com/cmux-tui/channels/{branch}.json"), ()),
    )

    def _probe(url: str, paths: tuple[str, ...]) -> tuple[float | None, Exception | None]:
        try:
            return lag_minutes(channel_commit(url), branch, now, paths), None
        except Exception as err:  # noqa: BLE001 - one unread file must not hide the other
            return None, err

    lags: dict[str, float | None] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(channels)) as pool:
        futs = [(name, pool.submit(_probe, url, paths)) for name, url, paths in channels]
        for name, fut in futs:
            lag, err = fut.result()
            if err is not None:
                print(f"::warning title={name} channel unread::{err}")
            else:
                lags[name] = lag
    bounds = {"Cloud machine": float(os.environ.get("CLOUD_ALARM_MIN", "90")),
              "acpmux": float(os.environ.get("HEAL_ALARM_MIN", "180"))}
    for name, lag in lags.items():
        print(f"channel-lag-alarm: {name} lag {'unknown' if lag is None else f'{lag:.0f} min'} (alarm {bounds[name]:.0f})")
    lines = lag_alarm_lines(lags, bounds)
    for line in lines:
        print(line)
    return 1 if any(line.startswith("::error") for line in lines) else 0


def main() -> int:
    dry = "--dry-run" in sys.argv[1:]
    if "--lag-alarm" in sys.argv[1:]:
        return lag_alarm_main()
    if "--cloud-machine" in sys.argv[1:]:
        return cloud_main(dry)
    repo = os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux")
    branch = os.environ.get("BRANCH", "feat-cmux-next")
    url = os.environ.get("CHANNEL_URL", f"https://files.cmux.com/cmux-tui/channels/{branch}.json")
    mac_url = os.environ.get("MAC_LIVE_URL", MAC_LIVE_URL)
    now = time.time()

    def _read_feat() -> tuple[str, float | None]:
        c = channel_commit(url)
        return c, lag_minutes(c, branch, now)

    def _read_mac() -> tuple[str, float | None, Exception | None]:
        try:
            c = channel_commit(mac_url)
            return c, lag_minutes(c, branch, now), None
        except Exception as err:  # noqa: BLE001 - an unread Mac live file must not stop the acpmux channel's heal
            return "", None, err

    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        feat_fut = pool.submit(_read_feat)
        mac_fut = pool.submit(_read_mac)
        runs_fut = pool.submit(gh, "GET", f"repos/{repo}/actions/workflows/{WORKFLOW}/runs?branch={branch}&per_page=20")
        commit, feat_lag = feat_fut.result()
        mac_commit, mac_lag, mac_err = mac_fut.result()
        if mac_err is not None:
            print(f"::warning title=Mac live channel unread::{mac_err}")
        # An unknown acpmux lag stays unknown (its commit left the fetched history: act), whatever the Mac file says.
        lag = None if feat_lag is None else worst_lag(feat_lag, mac_lag)
        runs = parse_runs(runs_fut.result())
    action, run_id, why = decide(lag, runs, now,
                                 lag_bound=float(os.environ.get("HEAL_LAG_MIN", "45")),
                                 rerun_max_age_h=float(os.environ.get("HEAL_RERUN_MAX_AGE_H", "6")),
                                 max_attempt=int(os.environ.get("HEAL_MAX_ATTEMPT", "3")),
                                 starve_min=float(os.environ.get("HEAL_STARVE_MIN", "120")),
                                 dispatch_bound_min=float(os.environ.get("HEAL_DISPATCH_BOUND_MIN", "90")),
                                 compile_red=lambda run_id: failed_on_compile_error(repo, run_id),
                                 daemon_red=lambda run_id: daemon_tests_red(repo, run_id),
                                 doomed=lambda run_id: required_job_failed(
                                     gh("GET", f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")))
    mac_txt = "unknown" if mac_lag is None else f"{mac_lag:.0f} min"
    print(f"channel-heal: channel {commit[:12] or '?'} mac-live {mac_commit[:12] or '?'} (lag {mac_txt}) "
          f"action={action} {why}")
    lines = [found for found in (alarm(feat_lag, runs, float(os.environ.get("HEAL_ALARM_MIN", "180"))),
                                 mac_live_alarm(mac_lag, runs, float(os.environ.get("MAC_LIVE_ALARM_MIN", "180"))))
             if found]
    line = "\n".join(lines) or None
    if dry or action in ("fresh", "waiting", "hold"):
        if line:
            print(line)
        return 1 if line and not dry else 0
    if action == "rerun":
        gh("POST", f"repos/{repo}/actions/runs/{run_id}/rerun-failed-jobs")
        print(f"channel-heal: reran the failed jobs of https://github.com/{repo}/actions/runs/{run_id}")
    else:
        gh("POST", f"repos/{repo}/actions/workflows/{WORKFLOW}/dispatches", {"ref": branch})
        print(f"channel-heal: dispatched {WORKFLOW} on {branch}")
    if line:
        print(line)
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except GhError as err:
        print(f"::error title=channel heal could not reach GitHub::{err}", flush=True)
        sys.exit(1)
