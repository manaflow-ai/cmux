#!/usr/bin/env python3
"""nightly-next is one latest-wins loop on the nightly mini.

Leo, 2026-11-06: "when it finishes, it starts another one, like the latest one at that
present moment". One run at a time does the whole pipeline; the push group keeps one pending place,
which the newest arrival takes. A failed run is retried at the newest commit by the loop itself
(retry-nightly-next), in the same group, and main's feed watch resume builds nothing: run
42251281669 (a watch resume of an older run) signed beside push run 42244796779 and held its
publish 23 min.

A loop run holds the push group only through publish and the GitHub release (whose body and tag the next
run's decide reads), then dispatches the deltas, notes, reel and PR comments as a run-scoped run
(dispatch-published-in). Holding it through that whole tail made the newest head wait about 79 min per
cycle (172 of 198 push runs replaced while pending in 26 h, 2026-11-07).
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
from nightly_workflow_text import nightly_text  # noqa: E402  (decide's script lives in scripts/ci/nightly-steps/decide.cjs)


def leave_slot(heads: list[str], tip: str, *, feat: str = "", created_min_ago: float = 0.5,
               started_min_ago: float = 0.0, job_queue_seconds: int = 0, newer_run: str = "77",
               newer_building: int = 1, **env_extra) -> str:
    """Runs resolve-leave-build-slot.sh with a gh whose nightly-next ref answers `heads` in turn (the last one
    repeats), feat-cmux-next answers `feat`, the run was created `created_min_ago` minutes ago, its first job was
    queued `started_min_ago` minutes ago and its started jobs sat `job_queue_seconds` in their queues."""
    import datetime as dt
    import os
    import subprocess
    import tempfile
    ago = lambda minutes: (dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=minutes)).strftime("%Y-%m-%dT%H:%M:%SZ")
    created, started = ago(created_min_ago), ago(started_min_ago)
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "heads").write_text("\n".join(heads) + "\n")
        fake = Path(tmp) / "gh"
        fake.write_text(f"""#!/bin/sh
case "$2" in
  */heads/nightly-next) n=$(cat {tmp}/n 2>/dev/null || echo 1); sed -n "${{n}}p" {tmp}/heads | grep . || tail -n 1 {tmp}/heads
                        echo $((n + 1)) > {tmp}/n ;;
  */heads/feat-cmux-next) echo {feat} ;;
  list) [ -n "{newer_run}" ] && echo {newer_run} ;;
  */actions/runs/{newer_run or "none"}/jobs*) echo {newer_building} ;;
  */actions/runs/*/jobs*) echo "{started} {job_queue_seconds}" ;;
  */actions/runs/*) echo {created} ;;
esac
""")
        fake.chmod(0o755)
        git = Path(tmp) / "git"
        git.write_text(f"""#!/bin/sh
[ "$1" = -C ] && shift 2
[ "$1" = ls-remote ] || exit 1
n=$(cat {tmp}/n 2>/dev/null || echo 1); h=$(sed -n "${{n}}p" {tmp}/heads | grep .) || h=$(tail -n 1 {tmp}/heads)
echo $((n + 1)) > {tmp}/n
[ -n "$h" ] && printf '%s\\trefs/heads/nightly-next\\n' "$h"
""")
        git.chmod(0o755)
        out = Path(tmp) / "out"
        env = {key: value for key, value in os.environ.items() if key not in ("LOOP_RETRY", "SUPERSEDE_SKIP")}
        env.update(PATH=f"{tmp}:{os.environ['PATH']}", GITHUB_OUTPUT=str(out), TIP_SHA=tip, REPOSITORY="o/r",
                   GITHUB_RUN_ID="1", YIELD_MINUTES="1", YIELD_POLL_SECONDS="0")
        env.update(env_extra)
        subprocess.run(["bash", str(ROOT / "scripts/ci/nightly-steps/resolve-leave-build-slot.sh")], env=env,
                       check=True, capture_output=True, timeout=120)
        return out.read_text()


def main() -> int:
    """Run the workflow assertions and shell fixtures only on explicit execution."""
    TEXT = nightly_text()
    DOC = yaml.safe_load(TEXT)
    JOBS = DOC["jobs"]
    failures: list[str] = []

    group = str(DOC.get("concurrency", {}).get("group", ""))
    if "github.event_name == 'workflow_dispatch' && inputs.nightly_next_loop_retry != ''" not in group:
        failures.append("the loop's retry dispatch must take the nightly-next push group")
    inputs = DOC.get(True, DOC.get("on", {})).get("workflow_dispatch", {}).get("inputs", {})
    if "nightly_next_loop_retry" not in inputs:
        failures.append("workflow_dispatch needs the nightly_next_loop_retry input")

    retry = JOBS.get("retry-nightly-next")
    if retry is None:
        failures.append("no retry-nightly-next job retries a failed run")
    else:
        cond = str(retry.get("if", ""))
        for term in ("!cancelled()", "needs.publish-nightly.result != 'success'", "github.ref == 'refs/heads/nightly-next'",
                     "needs.decide.outputs.should_build == 'true'", "needs.decide.outputs.no_publish != 'true'"):
            if term not in cond:
                failures.append(f"retry-nightly-next must run only after a failed nightly-next build ({term})")
        if (retry.get("permissions") or {}).get("actions") != "write":
            failures.append("retry-nightly-next dispatches nightly.yml: it needs actions: write")
        steps = retry.get("steps", [])
        mint_index = next((i for i, step in enumerate(steps) if step.get("id") == "retry-gh-app-token"), None)
        if mint_index is None:
            failures.append("retry-nightly-next must mint a release App token before dispatching")
        else:
            mint = steps[mint_index]
            if mint.get("uses") != "actions/create-github-app-token@bcd2ba49218906704ab6c1aa796996da409d3eb1":
                failures.append("retry-nightly-next must use the pinned release App token action")
            token_permissions = mint.get("with") or {}
            if token_permissions.get("permission-actions") != "write":
                failures.append("retry-nightly-next's release App token needs actions: write")
            if token_permissions.get("permission-contents") != "read":
                failures.append("retry-nightly-next's release App token needs contents: read")
        install_index = next((i for i, step in enumerate(steps) if "gh_app_token.sh --install" in str(step.get("run", ""))), None)
        if install_index is None:
            failures.append("retry-nightly-next must install the release App gh wrapper")
        elif mint_index is not None and install_index <= mint_index:
            failures.append("retry-nightly-next must install the release App gh wrapper after minting it")
        else:
            install_env = steps[install_index].get("env") or {}
            if "steps.retry-gh-app-token.outputs.token" not in str(install_env.get("GH_APP_TOKEN", "")):
                failures.append("retry-nightly-next must pass the minted release App token to the gh wrapper")
            if install_env.get("GH_FALLBACK_TOKEN") != "${{ github.token }}":
                failures.append("retry-nightly-next must keep github.token as the gh wrapper fallback")
        body = "\n".join(str(step.get("run", "")) for step in retry.get("steps", []))
        # The step's run block lives in scripts/ci/nightly-steps/ (nightly.yml's size budget).
        for script in re.findall(r"scripts/ci/nightly-steps/[\w.-]+\.sh", body):
            body += "\n" + (ROOT / script).read_text()
        if "head=$(ref_sha nightly-next)" not in body and "git/ref/heads/nightly-next" not in body:
            failures.append("retry-nightly-next must read the nightly-next head before dispatch")
        for piece in ('"$head" != "$SHA"', '-gt 2', "nightly_next_loop_retry=",
                      "gh workflow run nightly.yml"):
            if piece not in body:
                failures.append(f"retry-nightly-next must check the head, cap at two and dispatch ({piece})")
        # A push can land between the head check and the dispatch and lose its pending place to the retry;
        # the retry then runs at that newer head, so resuming this run's unsigned app would publish the older one.
        if "nightly_next_unsigned_run" in body:
            failures.append("retry-nightly-next must build the head again, never resume this run's unsigned app")
        runs_on = workflow_jobs.single_runs_on(retry)
        expected = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret-nightly' }}"
        if runs_on != expected:
            failures.append("retry-nightly-next must use the reserved NIGHTLY control runner, with Ubuntu only for forks")

    # A loop run's group ends at the GitHub release: the deltas, notes and comments are dispatched.
    dispatch = JOBS.get("dispatch-published-in")
    if dispatch is None:
        failures.append("a loop run must dispatch its tail after the GitHub release (dispatch-published-in)")
    else:
        dispatch_needs = dispatch.get("needs") or []
        if "publish-nightly-next-github" not in dispatch_needs:
            failures.append("dispatch-published-in must wait for the GitHub release: the next decide reads its body and tag")
        if "needs.published-build.outputs.run_tail != 'true'" not in str(dispatch.get("if", "")):
            failures.append("dispatch-published-in must dispatch only from a loop run (run_tail)")
    run_tail = str((JOBS.get("published-build", {}).get("outputs") or {}).get("run_tail", ""))
    if "github.event_name != 'push' && inputs.nightly_next_loop_retry == ''" not in run_tail:
        failures.append("published-build's run_tail must be false in a push run and in the loop's retry")
    for name in ("generate-nightly-deltas", "sign-release-notes", "published-in"):
        if "needs.published-build.outputs.run_tail == 'true'" not in str(JOBS.get(name, {}).get("if", "")):
            failures.append(f"{name} must not hold a loop run's push group (run_tail)")

    # A loop retry that started just before a newer push leaves the build slot to that push's run (runs 43395284047
    # and 43395323737, 2026-11-13: retry 2 of c31b2b678 was dispatched at 08:42:11, nightly-next moved to 7341dd7 at
    # 08:42:29, and the push run waited 19 min for a retry of the older commit). The check runs in resolve, before any
    # build job starts, so no started build is ever left; the push run is pending in the same group and builds the head.
    resolve_steps = {step.get("id"): step for step in JOBS["resolve-nightly-cmux-tui-client"].get("steps", [])}
    leave = resolve_steps.get("superseded") or {}
    leave_if = " ".join(str(leave.get("if", "")).split())
    # Latest wins at the slot (runs 43558081148 and 43560964857, 2026-11-14): push run 43558081148 of a22a4eb1 waited
    # 23 min in the group behind another build, started at 05:06 with 20 newer feat-cmux-next commits and built the old
    # head; it failed and its retry built a22a4eb1 again (60.9 min from landing to the feed). Every push run and retry
    # reaches the step; the script waits there for the tick's promotion when the run is stale (a retry, or a push that
    # waited YIELD_STALE_MINUTES in the group) and feat-cmux-next moved, and main's rolling rule counts a run in this
    # step as no holder (LEAVE_SLOT_STEP in scripts/ci/nightly_next_rolling.py).
    if leave.get("name") != "Leave the build slot to a newer nightly-next push":
        failures.append("main's rolling rule finds the waiting run by this step's name; keep it")
    # Follow the shared decision through both ends. A push-only producer would strand loop retries.
    push_like = " ".join(str(JOBS["decide"]["outputs"].get("push_like", "")).split())
    if ("needs.decide.outputs.push_like == 'true'" not in leave_if
            or "github.event_name == 'push' || inputs.nightly_next_loop_retry != ''" not in push_like):
        failures.append("every push run and loop retry reaches the leave-slot step (the script decides whether it waits)")
    if "github.ref == 'refs/heads/nightly-next'" not in leave_if:
        failures.append("only nightly-next runs leave the build slot")

    OLD_HEAD, NEW_HEAD = "c31b2b6786669f7d25210f6496653b58bcc71dd3", "7341dd7bef6021463ef2ad54a9189502e8361adf"
    FEAT_TIP = "fdb12f557063a1c5d4bb55b4ef47c6e70f6ef0b3"
    if leave_slot([NEW_HEAD], OLD_HEAD, LOOP_RETRY="1").strip() != "superseded=true":
        failures.append("a loop retry whose head nightly-next moved past must leave the build slot")
    if leave_slot([NEW_HEAD], OLD_HEAD, SUPERSEDE_SKIP="1").strip() != "superseded=true":
        failures.append("a push run leaves a moved head at once with vars.NIGHTLY_NEXT_SUPERSEDE_SKIP == '1'")
    if leave_slot([OLD_HEAD], OLD_HEAD, LOOP_RETRY="1").strip() != "superseded=false":
        failures.append("a run at the nightly-next head with nothing newer on feat-cmux-next keeps the build slot")
    if leave_slot([""], OLD_HEAD, LOOP_RETRY="1").strip() != "superseded=false":
        failures.append("an unread nightly-next ref keeps the build slot")
    # The a22a4eb1 case: the run is stale and feat-cmux-next moved; the tick promotes a newer commit while it waits.
    if leave_slot([NEW_HEAD], OLD_HEAD, feat=FEAT_TIP, created_min_ago=23).strip() != "superseded=true":
        failures.append("a push run that waited 23 min in the group leaves to an already promoted head, with one read and no wait")
    # The livelock of 2026-12-16: a stale run leaves only for a newer run that already builds; one whose build has not
    # started, or whose jobs do not read, keeps the slot and builds its own commit.
    if leave_slot([NEW_HEAD], OLD_HEAD, feat=FEAT_TIP, created_min_ago=23, newer_building=0).strip() != "superseded=false":
        failures.append("a stale run must build when the newer nightly-next run has not started building (no yield chain)")
    if leave_slot([NEW_HEAD], OLD_HEAD, feat=FEAT_TIP, created_min_ago=23, newer_run="").strip() != "superseded=false":
        failures.append("a stale run must build when the newer nightly-next run does not read")
    if leave_slot([NEW_HEAD], OLD_HEAD, feat=FEAT_TIP, LOOP_RETRY="1").strip() != "superseded=true":
        failures.append("a loop retry leaves to an already promoted newer commit")
    if leave_slot([OLD_HEAD, NEW_HEAD], OLD_HEAD, feat=FEAT_TIP, created_min_ago=1).strip() != "superseded=false":
        failures.append("a fresh push run never waits for a promotion")
    if leave_slot([OLD_HEAD], OLD_HEAD, feat=FEAT_TIP, created_min_ago=23, YIELD_MINUTES="0").strip() != "superseded=false":
        failures.append("a stale run with nothing promoted builds its own commit at once")
    # Run 44893172356 of 89a0aaea (2026-11-21): created 7 min before this step, but its first job started at once; its
    # own decide and tree-pending steps are not a wait in the group, so it builds now instead of waiting YIELD_MINUTES.
    import time
    began = time.monotonic()
    if leave_slot([OLD_HEAD], OLD_HEAD, feat=FEAT_TIP, created_min_ago=7, started_min_ago=6.9,
                  YIELD_MINUTES="6").strip() != "superseded=false" or time.monotonic() - began > 60:
        failures.append("a push run whose own jobs took 7 min, with no wait before its first job, builds at once")
    # A resolve job queued 6 min for a busy nightly mini did wait for the slot.
    if leave_slot([NEW_HEAD], OLD_HEAD, feat=FEAT_TIP, created_min_ago=8, started_min_ago=7.9,
                  job_queue_seconds=360).strip() != "superseded=true":
        failures.append("a push run whose jobs sat 6 min in their runner queues is stale and leaves to the promotion")
    if leave_slot([OLD_HEAD], OLD_HEAD, feat=FEAT_TIP, created_min_ago=8, started_min_ago=7.9, job_queue_seconds=-1,
                  YIELD_MINUTES="6").strip() != "superseded=false":
        failures.append("an unreadable jobs list keeps the slot")

    decide = "\n".join(str(step.get("with", {}).get("script", "")) for step in JOBS["decide"].get("steps", []))
    if "resumeOutsideLoop" not in decide or "if (resumeOutsideLoop) shouldBuild = false;" not in decide:
        failures.append("decide must build nothing for an unsigned resume the loop did not ask for")
    if "LOOP_RETRY" not in decide:
        failures.append("decide must validate nightly_next_loop_retry")

    if failures:
        print("FAIL: nightly-next single loop\n  " + "\n  ".join(failures))
        return 1
    print("PASS: nightly-next single loop")
    return 0


if __name__ == "__main__":
    sys.exit(main())
