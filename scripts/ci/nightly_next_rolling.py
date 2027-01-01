#!/usr/bin/env python3
"""The nightly-next tick's rolling rule: promote now, or let a running build cover the wait.

The tick (nightly-next-tick.yml) runs at landing (a feat-cmux-next Release
compile or cmux-tui tree finishing), when a nightly-next build finishes, and on
a 10-minute backstop cron. Promoting on every one of those would start a
Release build per landing, which is what six concurrent builds on 2026-10-28
came from. Waiting for a 30-minute cron instead kept the feed 45-50 minutes
behind each landing. The rule in between (Leo, 2026-10-28: "every 30 mins or so
you do it / within 30min you replace"; rulebook, Nightly freshness: "a newer tip
builds alongside a running one instead of waiting behind it"):

- nothing is building the newest nightly-next commit: promote now, so a landing
  on a quiet branch starts its build within minutes;
- a nightly-next push run is building (any commit's, not only the head's): wait.
  nightly-next pushes share one concurrency group (nightly.yml on feat-cmux-next,
  nightly-build-nightly-next-push, since 2026-11-05), so a promotion beside a
  running build starts nothing beside it: GitHub cancels the run already waiting
  on the group. Promoting every window that way cancelled 13 of 17 nightly-next
  builds on 2026-11-12 00:40-02:56Z (Leo, ask-4f5b99b22b: "I THOUGHT WE FUCKING
  STOPPED DOING THAT BULLSHIT LONG AGO"). The build's own finish starts a tick
  (workflow_run on Nightly macOS build), which promotes the newest tip then, so
  a burst of landings still becomes one build of the newest tip and no build is
  ever cancelled. --window-minutes now only spaces starts when a run list lags.
- even cadence (--cadence-minutes, CADENCE_MINUTES): a promotion that would start a
  build waits until the newest start is that old, whatever is building, so starts
  are at least one cadence apart and the start that is due takes the newest
  buildable commit, coalescing every landing in between (newest push wins). A gap
  already longer than the cadence promotes at once. Before it, "nothing is
  building" promoted at once however young the newest start was: two starts a
  minute apart on 2026-11-25 (01:03/01:04Z, 04:03/04:04Z) and 25 starts under 10
  minutes apart in 48 h (Leo, 2026-11-25, ask-f1544451a4: "at least evenly space
  them out a bit instead of nothing for 3 hours then 3 at once?").

"Building" means holding the push group (nightly_next_feed_watch.holds_push_group: a
push or the loop's retry dispatch; run_holds_group): a run whose nightly-next-one ran
holds it only until that job ends (the push slot is that job's group, nightly-next-one-push,
and its finish asks this tick through wake-nightly-next-tick), and holds it while that job
is queued or pending however long; a run of the split jobs still holds it through its tail;
and a run that has sat 10 minutes with nothing running and every queued job without a
runner holds nothing. A promotion run on
main that is still moving nightly-next counts as building for --promotion-minutes.
One exception: a retry of nightly-next's own head while a newer commit waits neither
holds nor counts as a start (retry_of). It leaves the slot only when a newer push
arrives, which waiting for it never let happen (19-41 min per retry, runs
43395284047 and 43440656795), so the rule promotes: a retry not yet past that step
yields, and one past it finishes with the newer push queued behind it, which then
starts at once. Its head is no longer nightly-next's then, so it holds again.

A run waiting in its leave-slot step holds nothing either (leaving_slot): a stale run (a loop retry, or a push
that waited in the group behind another build) waits there for this promotion before any build job starts, and
leaves once nightly-next moves. The same holds for nightly-next-one's first step (LEAVE_ONE_STEP), where a run
admitted after a long wait at nightly-next-one-push checks again and leaves by skipping its build.

A holder whose nightly-next-one reached notarization (FINISH_STEPS; finishing) holds nothing while it is the only
open loop run: the tick promotes ONE run then, whose set-up runs during the notarize and publish and whose
nightly-next-one waits pending on nightly-next-one-push. Once that run is open the holder holds again, so no second
promotion ever replaces the pending job. run_holds_group (the feed watch's starvation guard) is unchanged.

Two slots (2026-11-21, design manaflow-ai/cmuxterm-hq#17011): feat-cmux-next's nightly-next-one picks a signer Mac
(pick-nightly-next-signer) and takes that Mac's group, nightly-next-one-push-<host>, so two builds can run at once,
one per signer Mac, each end to end. Measured: one build holds a signer 32.5 min (build 7.1, notarize 7.4, appcast
deltas 4.3, uploads 4.8), so with one slot a landing just after a build starts reaches the feed in about 65 min;
with two, about 37 min while landings are more than about 16 min apart. NIGHTLY_NEXT_SLOTS (--slots; the tick passes
vars.NIGHTLY_NEXT_SLOTS, default 1) is the cap: the rule promotes while fewer than that many open loop runs hold a
slot (run_holds_group, minus leaving_slot, minus a finishing holder while no more loop runs are open than slots) AND
none of them waits for one or uses the split workflow's shared group. Never a second pending run, so
GitHub never replaces a pending job and nothing is cancelled; PROMOTION_RACE_MINUTES still spaces two starts so two
picks don't see the same free Mac. A cap of 1 restores the one-slot admission rule above. Its early handoff at
notarization serializes execution only when both jobs use the legacy shared group. The holder test reads jobs by
name (nightly-next-one), so it covers both the legacy and per-host groups.

The overlap rule (Leo, 2026-12-08 23:10Z: "OVERLAP NOW"; _decide_overlap). With two or more slots and a newer
buildable commit waiting, a landing starts its run while earlier runs still build: only started builds (nightly-next-one
running, not yet notarizing) count against the slots; a run in set-up or whose nightly-next-one still waits for its
signer has started nothing and holds no slot (a newer run on the same signer's group may supersede that queued job,
never a started one); a repeat build (a second open run of a head, or a run of a head already published) holds no slot,
so a newer commit goes ahead of it; no signer stagger, and starts are at most OVERLAP_SPACING_MINUTES apart instead of
the cadence. A split-jobs run still holds, and one slot keeps every rule above unchanged. Before it, on 2026-12-08 a
landing waited p50 30 / p90 85 min with an earlier run in flight before its own run was created.

A refused promotion of a commit that diverges from nightly-next's head (finished without success, and neither
commit contains the other in the tick's checkout: git_diverged) is no start: main's promote job refused it ("is not
an ancestor of ... (compare status diverged); nothing promoted") and started no build. On 2026-12-02 the tick
requested 5a182f9b and 30f11258, commits on a line that does not hold nightly-next; each refusal read as "a build
started 30 s ago" and held the next tick too (14:24-14:58Z). One still running counts: decideNewest can promote a
request it evicted instead (promote-nightly-next.mjs), and so can one that finished green. The promote job's own
tick gap (tickGapWait) still spaces two moves of nightly-next.

A dispatch for one commit (a person, or the feed watch's starvation guard) gets the hold alone (--hold-only,
decide's hold_only): a running or starting build holds it, the cadence and the window do not. It skipped this
rule until 2026-11-29, when such a dispatch superseded 98fdc253's push run.

nightly-next's head comes from `git ls-remote` against the public repository
(no token, no API budget: on 2026-11-04 an exhausted installation budget failed
the refs API read and ticks 41791114042 and 41791169626 promoted nothing), and
from the refs API only when that fails. The gap from that head to the tip comes
from the tick's own checkout of feat-cmux-next (git_oldest_after), and from the
compare API only when the head is not in it; a tip already on nightly-next
reads nothing more and waits (there is nothing to promote). Every other read goes through the
API with the job's token. A head neither can read waits, with a
warning: the feed watch's dispatch for one commit skips this rule, so that costs
at most the backstop's delay. So does a failed run listing, and any other failed read while a
nightly-next push run created within RUN_LOOKBACK is not completed (or its creation is unreadable): that run
may wait at the push slot, and a promotion would get GitHub to cancel its pending job, a cancelled nightly
(may_wait_at_slot). Any other failed read, and a gap to the tip that cannot be
read, promotes, with a warning: the promotion ignores a request that does not
move nightly-next forward.

The fast pass (nightly_fast_pass.py; Leo, 2026-11-25: "when can we get the next nightly. like just the fast
pass way to go"): when everything between nightly-next's head and the tip is a safe fix (a few small commits,
none on the release surface, CI, build or dependency files; the diff read from this checkout, the
surface from main's .github/release-surface.txt), the even cadence is
FAST_PASS_CADENCE_MINUTES (5) instead of 10. Nothing else changes: a running build still holds the next start.

usage: nightly_next_rolling.py --repo OWNER/NAME --tip SHA [--window-minutes 10] [--cadence-minutes 20] [--slots N]
Writes go=true|false, fast_pass=true|false and reason=... to $GITHUB_OUTPUT when it is set.
"""
from __future__ import annotations

import argparse
from typing import NamedTuple
import datetime as dt
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import urllib.parse

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("nightly_next_feed_watch", HERE / "nightly_next_feed_watch.py")
watch = importlib.util.module_from_spec(_spec)
sys.modules.setdefault("nightly_next_feed_watch", watch)
_spec.loader.exec_module(watch)
_fast_spec = importlib.util.spec_from_file_location("nightly_fast_pass", HERE / "nightly_fast_pass.py")
fast_pass_rule = importlib.util.module_from_spec(_fast_spec)
sys.modules.setdefault("nightly_fast_pass", fast_pass_rule)
_fast_spec.loader.exec_module(fast_pass_rule)

WINDOW_MINUTES = 10.0
# The even cadence: no build starts within this many minutes of the newest start (a push run's creation, or a
# promotion that may still start one). Replaying the 97 nightly-next push starts of 2026-11-23 12:00Z to
# 2026-11-25 12:00Z: 25 starts came under 10 min after the one before (13 under 5); with 20 none comes under 20,
# the median gap goes 25.1 -> 29.0 min, and the newest commit a start takes waits at most 19.6 min more (p50 0).
# 20 then cost a landing up to 20 min of an idle wait before its build started: 2026-11-29 22:35-23:59Z, four
# landings waited 12-21 min with the slot free, and a 20-30 min build left no landing inside the 30 min goal
# (ask-f1544451a4, Leo: "within 30 minutes should be too"). 10 still spaces starts (none under 10 min apart) and
# caps that wait at 10 min. The tick's 5-minute cron runs the start that falls due.
# vars.NIGHTLY_NEXT_CADENCE_MINUTES overrides it; 0 is the rule before it.
CADENCE_MINUTES = 10.0
# A promotion run is created, decides and moves nightly-next in a few minutes;
# one older than this that has not finished is stuck, not about to start a build.
PROMOTION_MINUTES = watch.PROMOTION_MINUTES
PROMOTION_TITLE = watch.PROMOTION_TITLE
# nightly.yml's run-name for a promotion: the requested commit, behind its "dry-run:" and "tick:" prefixes.
PROMOTION_SHA = re.compile(r"^Promote nightly-next to (?:(?:dry-run|tick|workflow-only):)*([0-9a-fA-F]{40})$")
# A nightly run outlives its timeouts by less than this; an older one is not building.
RUN_LOOKBACK = dt.timedelta(hours=3)
# oldest_after's answer when the gap to the tip cannot be read.
UNKNOWN = "unknown"
# A promotion moves nightly-next in about 20 s and its push run appears within about 20 s more:
# a promotion created this recently counts as a start whatever its status reads, so a run list
# that has not caught up never reads as "nothing is building" (tick 40817979989 at 04:29:13
# promoted again 4 s after the promotion that moved nightly-next, before its run existed).
PROMOTION_RACE_MINUTES = watch.PROMOTION_RACE_MINUTES
# feat-cmux-next's resolve-nightly-cmux-tui-client step where a stale run (a loop retry, or a push that waited in
# the group behind another build) waits for a newer promotion before any build job starts
# (resolve-leave-build-slot.sh). A run in it builds nothing yet and leaves once nightly-next moves.
RESOLVE_JOB = "resolve-nightly-cmux-tui-client"
LEAVE_SLOT_STEP = "Leave the build slot to a newer nightly-next push"
# The same check again as nightly-next-one's first step, once its group (nightly-next-one-push) admits it: a run that
# waited there while newer commits landed waits in this step for a promotion and leaves by skipping its build.
ONE_JOB = "nightly-next-one"
LEAVE_ONE_STEP = "Leave the push slot to a newer nightly-next push"
LEAVE_STEPS = {RESOLVE_JOB: LEAVE_SLOT_STEP, ONE_JOB: LEAVE_ONE_STEP}
# The signer visit once nightly-next-one's notarize, DMG and publish run off the signer (feat-cmux-next's
# nightly-next-sign-app). It holds the signer's push group and ends when signing ends, so it is the run's slot job.
SIGN_JOB = "nightly-next-sign-app"
# The off-signer Release compile that precedes nightly-next-one (feat-cmux-next's nightly.yml since 2026-12-08/09).
# While it compiles (~19 min on the build Mac) nightly-next-one does not exist yet (it needs nightly-next-build):
# without counting it, _decide_overlap() saw 0 of N slots building and promoted every ~5-6 min, piling 5+ concurrent
# builds onto the builder pool while every run yielded upon reaching nightly-next-one (2026-12-11 self-starvation).
BUILD_JOB = "nightly-next-build"
# nightly-next-one's steps from which its run is finishing: feat-cmux-next's nightly-next-one asks this tick in the first,
# just before the second, so the next run's promotion, preflight, decide and resolve run during the holder's notarize
# and publish instead of after it (4.7 min, 21:38:45 to 21:43:25; push runs 43634178843, 43642011551, 43644053566
# waited 19.6-26.8 min from landing to run created). The promoted run's nightly-next-one waits pending on
# nightly-next-one-push until the slot frees (finishing, below).
FINISH_STEPS = ("Ask main's nightly-next tick at notarization", "Notarize app ticket through final DMG")
# How many loop runs may hold a slot at once (NIGHTLY_NEXT_SLOTS; the tick passes vars.NIGHTLY_NEXT_SLOTS). 1 is the
# one-slot rule and the rollback; 2 is one build per signer Mac (design hq#17011).
SLOTS = 1
# Up to one per signer Mac in the runner census (nightly_next_signer_pick.py takes every host carrying the signer
# label); 2026-12-06 three were online (cmux30, cmux32, ultra1) while the cap held two builds at once.
MAX_SLOTS = 4
# With 2 slots, the second start waits until the first has run SIGNER_STAGGER_MINUTES, half the measured build (run
# 44907462015: 33.6 min from run start to nightly-next-one's end): two builds started together finish together, and a
# landing just after them waits for both. Replaying the 809 feat-cmux-next landings of 2026-11-20 15:00Z to 2026-11-21
# 15:00Z with that build: p95 merge-to-feed 66.2 min on one slot, 58.1 on two started at once, 50.1 on two half a
# build apart.
SIGNER_STAGGER_MINUTES = 16.0
# The build those halves are of; with N slots the next start waits a build over N (16 min at 2, ~10.7 at 3), so N
# builds finish evenly apart instead of the third waiting the two-slot stagger.
SIGNER_BUILD_MINUTES = 2 * SIGNER_STAGGER_MINUTES
# The overlap rule's spacing (Leo, 2026-12-08: "OVERLAP NOW"): with two or more slots and a newer buildable commit
# waiting, a start waits at most this long after the newest one, not the one-slot cadence. It stays above
# PROMOTION_RACE_MINUTES so two signer picks never read the same free Mac. On 2026-12-08 3fc62c3a passed its golden
# compile at 10:03Z and started at 10:40Z while repeat builds of 29ebc387 held the slots and the cadence ran.
OVERLAP_SPACING_MINUTES = 3.0

# Workflow and release-tooling-only deploys (Leo, 2026-12-15, cmux#84998: "What? But I don't want that. Why doesn't
# it like I merge and it just updates ASAP" / "Why do we even care about build slots for this? And why are all three
# occupied?"): when every file changed between nightly-next's head and the feat-cmux-next tip is workflow or
# release-tooling configuration (plus optional CI tests/docs, zero app source changes), advancing nightly-next needs
# no Nightly app-build slot (NIGHTLY_SKIP_UNCHANGED_APP=on skips the app compile when app inputs did not change).
# Strict fail-closed allowlist: any path outside these sets, any submodule/gitlink move (mode 160000), an empty
# diff, or an unreadable git range keeps workflow_only=False so normal app commits and mixed commits still respect
# the 3-slot concurrency limit.
WORKFLOW_ONLY_PRIMARY_PREFIXES = (
    ".github/",
    "scripts/release/",
    "scripts/ci/",
    "scripts/cmux-next/tests/",
)
WORKFLOW_ONLY_PRIMARY_FILES = frozenset({
    "scripts/prepare_candidate_plan.py",
    "scripts/stable_candidate_publish.py",
    "scripts/release_preflight_manifest.py",
    "scripts/cmux-next/request-nightly-next.sh",
    "scripts/cmux-next/continue-nightly-next.sh",
    "scripts/cmux-next/release-notes.py",
    "scripts/cmux-next/fetch-release-notes-span.sh",
})
WORKFLOW_ONLY_SUPPORTING_PREFIXES = (
    "tests/",
    "docs/ci/",
    "docs/release/",
)


class WorkflowOnlyVerdict(NamedTuple):
    workflow_only: bool
    reason: str
    files: int = 0


def is_workflow_only_primary(path: str) -> bool:
    return path in WORKFLOW_ONLY_PRIMARY_FILES or path.startswith(WORKFLOW_ONLY_PRIMARY_PREFIXES)


def is_workflow_only_supporting(path: str) -> bool:
    return path.startswith(WORKFLOW_ONLY_SUPPORTING_PREFIXES)


def classify_workflow_only(raw_modes: list[tuple[str, str, str]]) -> WorkflowOnlyVerdict:
    """Classify git diff --no-renames --raw entries as workflow/release-tooling-only (fail closed)."""
    if not raw_modes:
        return WorkflowOnlyVerdict(False, "no changed files in range")
    primary = 0
    for old_mode, new_mode, path in raw_modes:
        if old_mode == "160000" or new_mode == "160000":
            return WorkflowOnlyVerdict(False, f"{path} is a submodule change", len(raw_modes))
        if is_workflow_only_primary(path):
            primary += 1
        elif not is_workflow_only_supporting(path):
            return WorkflowOnlyVerdict(False, f"{path} is outside workflow/release tooling", len(raw_modes))
    if primary == 0:
        return WorkflowOnlyVerdict(False, "no workflow or release-tooling file changed", len(raw_modes))
    return WorkflowOnlyVerdict(
        True,
        f"{len(raw_modes)} file(s), all workflow/release tooling (0 app source changes)",
        len(raw_modes),
    )


def evaluate_workflow_only(base: str, tip: str, git=None) -> WorkflowOnlyVerdict:
    """Classify base..tip from the local git checkout; any error fails closed to workflow_only=False."""
    def run(*args: str) -> str:
        if git is not None:
            return git(*args)
        return subprocess.run(["git", *args], check=True, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=60).stdout

    try:
        run("merge-base", "--is-ancestor", base, tip)
        raw_modes: list[tuple[str, str, str]] = []
        fields = run("diff", "--no-renames", "--raw", "-z", base, tip).split("\0")
        for meta, path in zip(fields[0::2], fields[1::2]):
            modes = meta.lstrip(":").split()
            if len(modes) >= 2 and path:
                raw_modes.append((modes[0], modes[1], path))
    except (OSError, subprocess.SubprocessError) as error:
        return WorkflowOnlyVerdict(False, f"could not read {base[:12]}..{tip[:12]} ({type(error).__name__})")
    return classify_workflow_only(raw_modes)


def signer_stagger(slots: int) -> float:
    """Minutes after the newest start before another may start beside a running build: one build over `slots`."""
    return round(SIGNER_BUILD_MINUTES / max(2, slots), 1)


def leaving_slot(jobs: list[dict]) -> bool:
    """Whether a run waits in a leave-slot step (resolve's, or nightly-next-one's first step) with no other job of it
    running: it yields to a promotion. Run 43558081148 of a22a4eb1 waited 23 min in the group, then built the old
    head beside 20 newer commits."""
    leaving = {job.get("name") for job in jobs if job.get("name") in LEAVE_STEPS and job.get("status") == "in_progress"
               and any(step.get("name") == LEAVE_STEPS[job.get("name")] and step.get("status") == "in_progress"
                       for step in job.get("steps") or [])}
    others = [job for job in jobs if job.get("name") not in leaving and (job.get("status") in ("in_progress", "waiting")
              or job.get("status") in ("queued", "pending", "requested") and job.get("runner_name"))]
    return bool(leaving) and not others


def slot_job(jobs: list[dict]) -> dict | None:
    """The job that holds a build/signer slot: the signer visit (SIGN_JOB) when the run has one, else nightly-next-one
    once it exists, else nightly-next-build while the off-signer Release compile runs.
    Leo, 2026-12-08: signer Macs do nothing but sign, so a run's slot frees when its signing ends."""
    sign = next((job for job in jobs if job.get("name") == SIGN_JOB and job.get("conclusion") != "skipped"), None)
    if sign is not None:
        return sign
    one = next((job for job in jobs if job.get("name") == ONE_JOB), None)
    if one is not None:
        return one
    return next((job for job in jobs if job.get("name") == BUILD_JOB and job.get("conclusion") != "skipped"), None)


def finishing(jobs: list[dict]) -> bool:
    """Whether a run's nightly-next-one is in progress at or past FINISH_STEPS (asking the tick, notarizing,
    publishing, the post-feed uploads): it builds nothing more, and the slot frees when it ends. A skipped step (a run
    that left the slot, or one that failed before notarization) is not reached."""
    for job in jobs:
        if job.get("name") != ONE_JOB or job.get("status") != "in_progress":
            continue
        return any(step.get("name") in FINISH_STEPS and (step.get("status") == "in_progress" or step.get(
            "status") == "completed" and step.get("conclusion") in ("success", "failure"))
            for step in job.get("steps") or [])
    return False


def can_share_slot_capacity(jobs: list[dict]) -> bool:
    """Only a started one-job build is eligible for parallel admission, not setup, a waiter or split jobs."""
    return any(job.get("name") == ONE_JOB and job.get("status") == "in_progress" for job in jobs)


def retry_may_be_replaced(jobs: list[dict]) -> bool:
    """Whether a lone retry of nightly-next's head waits where a promotion would get it replaced: its
    nightly-next-one exists and is queued, pending or waiting (the push slot's one pending job), or the run
    lists no job yet (pending on its concurrency group). Anywhere else (decide, resolve, a running build) it is
    ignored as on main: in one-job mode its group is run-<id> until nightly-next-one exists, so nothing pending
    is replaced, and resolve's "Leave the build slot" only polls the ref for 6 minutes without asking the tick,
    so waiting on it rebuilt the failed commit while the newer one waited ~30 min."""
    if not jobs:
        return True
    one = next((job for job in jobs if job.get("name") == ONE_JOB), None)
    return one is not None and one.get("status") not in ("completed", "in_progress")


def slots_from(value) -> int:
    """Clamp to the signer pool's capacity; unset or unreadable keeps the one-slot rule."""
    try:
        return min(MAX_SLOTS, max(1, int(str(value).strip())))
    except (TypeError, ValueError):
        return SLOTS


def may_wait_at_slot(now: dt.datetime, runs: list[dict]) -> str:
    """A push-group run that may still have a job waiting at the push slot: not completed and created within
    RUN_LOOKBACK, or with a creation that can't be read. A promotion while one waits gets GitHub to replace (cancel)
    its pending job, so a failed read never promotes past it. "" when every run is ruled out."""
    for run in runs:
        if run.get("status") == "completed":
            continue
        try:
            if now - watch.parse_time(run["created_at"]) > RUN_LOOKBACK:
                continue
        except (KeyError, TypeError, ValueError, AttributeError):
            pass
        return f"nightly-next run {run.get('html_url', run.get('id'))} may be waiting at the push slot"
    return ""


def youngest_start(now: dt.datetime, starts: list[dict], promotions: list[dict],
                   promotion_minutes: float = PROMOTION_MINUTES) -> float | None:
    """Minutes since the newest build start: a nightly-next push run's creation, or a promotion that
    may still start one (its run may not be listed yet): one still running and younger than
    `promotion_minutes`, or a finished one younger than PROMOTION_RACE_MINUTES. None when there is
    none."""
    ages = []
    for run in starts:
        try:
            ages.append((now - watch.parse_time(run["created_at"])).total_seconds() / 60)
        except (KeyError, TypeError, ValueError):
            continue
    for run in promotions:
        age = watch.promotion_may_start(run, now, promotion_minutes)
        if age is not None:
            ages.append(age)
    ages = [age for age in ages if age >= 0]
    return min(ages) if ages else None


def refused_as_diverged(run: dict, head: str, diverged) -> bool:
    """Whether a promotion run finished without success and asked for a commit that diverges from nightly-next's
    head: main's promote job refused it and it started no build. Running, or green (decideNewest may have promoted
    a request it evicted), it is a start. Any doubt (no commit in its title, an unread ancestry) is False, so the
    promotion counts as a start, as before."""
    if run.get("status") != "completed" or run.get("conclusion") == "success":
        return False
    match = PROMOTION_SHA.match(str(run.get("display_title") or "").strip())
    if not match:
        return False
    try:
        return bool(diverged(head, match.group(1).lower()))
    except Exception:  # noqa: BLE001 - an unread ancestry keeps the promotion as a start
        return False


def git_diverged(head: str, sha: str) -> bool:
    """Whether nightly-next's head and `sha` diverge in the tick's checkout: both there, and neither an ancestor of
    the other. A shallow checkout whose cut lies between them answers False (the cut can hide a path from one to the
    other), as does any failed read: the promotion then counts as a start."""
    def git(*args: str) -> subprocess.CompletedProcess:
        return subprocess.run(["git", *args], capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60)

    try:
        if head.lower() == sha.lower():
            return False
        # --is-ancestor exits 1 for "no", and something else for a commit it cannot read.
        if git("merge-base", "--is-ancestor", head, sha).returncode != 1:
            return False
        if git("merge-base", "--is-ancestor", sha, head).returncode != 1:
            return False
        if git("rev-parse", "--is-shallow-repository").stdout.strip() != "false":
            where = git("rev-parse", "--path-format=absolute", "--git-path", "shallow")
            if where.returncode != 0 or not where.stdout.strip():
                return False
            path = Path(where.stdout.strip())
            cut = set(path.read_text(encoding="utf-8").split()) if path.is_file() else set()
            between = git("rev-list", f"{head}...{sha}")
            if between.returncode != 0 or cut & set(between.stdout.split()):
                return False
        return True
    except (OSError, subprocess.SubprocessError, ValueError):
        return False


def cadence_wait(since_start: float | None, cadence_minutes: float) -> str:
    """Why a promotion waits for the even cadence, "" when the newest start is a cadence old (or there is none)."""
    if since_start is None or not cadence_minutes or since_start >= cadence_minutes:
        return ""
    return (f"the newest build started {since_start:.0f} of {cadence_minutes:g} min ago (even cadence); the next start, "
            f"for the newest buildable commit, is due in {cadence_minutes - since_start:.0f} min")


def retry_of(run: dict, head: str) -> bool:
    """Whether a run is the loop's retry dispatch ('Retry nightly-next (N of 2)') of `head`."""
    return (run.get("event") == "workflow_dispatch" and bool(watch.RETRY_TITLE.match(str(run.get("display_title") or "")))
            and (run.get("head_sha") or "").lower() == head.lower())


def superseded_pending(run: dict, jobs: list[dict], published) -> bool:
    """Whether an open push run holds nothing because its head is already in the feed and its nightly-next-one
    never started: queued or pending with no runner. A promotion can then only get that pending job replaced,
    and it would build a commit another run already published. 2026-11-30: push run 46511828638 of 0df778f
    waited at nightly-next-one pinned to cmux15 from 21:02Z with no runner while dispatch run 46513535192
    published 0df778f at 21:08Z; every tick read it as building ("every one of 2 slots is taken") and
    nightly-next stood still for over an hour with 112 commits waiting (tick 46523052191)."""
    if (run.get("head_sha") or "").lower() not in published:
        return False
    one = next((job for job in jobs if job.get("name") == ONE_JOB), None)
    return (one is not None and one.get("status") in ("queued", "pending", "requested")
            and not one.get("runner_name"))


def decide(now: dt.datetime, *, head: str, head_runs: list[dict], jobs_of,
           promotions: list[dict], oldest_waiting,
           window_minutes: float = WINDOW_MINUTES,
           promotion_minutes: float = PROMOTION_MINUTES,
           starts: list[dict] | None = None, slots: int = SLOTS,
           cadence_minutes: float = CADENCE_MINUTES,
           published: frozenset[str] | set[str] = frozenset(),
           diverged=None, hold_only: bool = False,
           workflow_only: bool = False, workflow_only_reason: str = "") -> tuple[bool, str]:
    """(promote now, why). published: heads (lowercase) a completed nightly-next run of any event already
    published (superseded_pending). head: nightly-next's commit; head_runs: nightly.yml runs on nightly-next
    for it; promotions: recent nightly.yml workflow_dispatch runs on main; oldest_waiting: the
    oldest feat-cmux-next commit after head and when it landed, None when nothing waits, or
    UNKNOWN (oldest_after); starts: recent nightly.yml push runs on nightly-next (any commit);
    diverged(head, sha): True when sha and head diverge for sure (main passes git_diverged). A promotion of
    such a commit that finished without success was refused by main's promote job and is no start (module
    docstring).

    hold_only (a tick dispatched for one commit: the feed watch's starvation backstop, or by hand): only
    a build that runs or is starting holds it (a push run in the group, a promotion moving nightly-next,
    a start younger than PROMOTION_RACE_MINUTES); the cadence, the window and the signer stagger do not.

    No new build starts while a nightly-next push run builds (they share one concurrency group,
    so it could only get the run waiting there cancelled); the next start is the newest
    buildable commit (the request walks from the tip). Measuring the window only from landing
    let every tick after a cmux-tui tree stall promote again (2026-10-29 04:25-04:30: three
    starts in four minutes, five builds in flight on contended runners); now the newest start
    must be a window old too. A started build is never cancelled. Every promotion also waits for
    the even cadence (cadence_wait), so starts are at least `cadence_minutes` apart."""
    slots = slots_from(slots)
    if not head:
        return True, "nightly-next is unreadable; asking as before"
    if diverged is not None:
        promotions = [run for run in promotions if not refused_as_diverged(run, head, diverged)]
    if workflow_only and oldest_waiting is not None:
        for run in promotions:
            if not (run.get("display_title") or "").startswith(PROMOTION_TITLE) or run.get("status") == "completed":
                continue
            try:
                age = (now - watch.parse_time(run["created_at"])).total_seconds() / 60
            except (KeyError, TypeError, ValueError):
                continue
            if age < promotion_minutes:
                return False, f"promotion run {run.get('html_url', run.get('id'))} is moving nightly-next"
        detail = f" ({workflow_only_reason})" if workflow_only_reason else ""
        return True, f"workflow-only deploy{detail}; bypassing {slots}-slot app-build limit and promoting immediately"
    every_open = {run.get("id") for run in [*head_runs, *(starts or [])]
                  if run.get("status") != "completed" and watch.holds_push_group(run)}
    timed_starts = [run for run in starts or [] if oldest_waiting is None or not retry_of(run, head)]
    building, skipped_retry = "", False
    since_start = youngest_start(now, timed_starts, promotions, promotion_minutes)
    if since_start is not None and since_start < PROMOTION_RACE_MINUTES:
        building = f"a build started {since_start * 60:.0f} s ago"
    for run in promotions if not building else []:
        if not (run.get("display_title") or "").startswith(PROMOTION_TITLE) or run.get("status") == "completed":
            continue
        try:
            age = (now - watch.parse_time(run["created_at"])).total_seconds() / 60
        except (KeyError, TypeError, ValueError):
            continue
        if age < promotion_minutes:
            building = f"promotion run {run.get('html_url', run.get('id'))} is moving nightly-next"
            break
    if not building:
        # Every recent push run, not only the head's: an older commit's build holding the push group
        # while the head's run waits on it is the case a promotion would cancel.
        seen, open_runs = set(), []
        for run in [*head_runs, *(starts or [])]:
            if run.get("id") in seen or run.get("status") == "completed" or not watch.holds_push_group(run):
                continue
            seen.add(run.get("id"))
            try:
                if now - watch.parse_time(run["created_at"]) > RUN_LOOKBACK:
                    continue
            except (KeyError, TypeError, ValueError):
                pass
            open_runs.append(run)
        busy_count = 0
        jobs_by_id: dict = {}

        def jobs_once(run: dict) -> list[dict]:
            if run.get("id") not in jobs_by_id:
                jobs_by_id[run.get("id")] = jobs_of(run)
            return jobs_by_id[run.get("id")]

        def only_open_holder(retry: dict) -> bool:
            """Whether no other open loop run holds the push group. A run whose nightly-next-one left the slot
            (or finished) keeps running its tail but holds nothing: 2026-11-29, push run 46214298365 of b9665b95
            left the slot at 02:25 and ran on to 02:33; tick 46215681987 at 02:27 counted two open runs, so it
            did not skip the head's retry 46215755555 (in resolve), read it as building and promoted nothing.
            That retry then left the slot too, and no nightly built from 02:25 to 02:55."""
            if len(every_open) == 1:
                return True
            others = [run for run in open_runs if run is not retry]
            if len(others) + 1 < len(every_open):
                # An open run outside RUN_LOOKBACK is not read here: keep the old answer.
                return False
            return not any(watch.run_holds_group(run, jobs_once(run), now) and not leaving_slot(jobs_once(run))
                           for run in others)

        if slots > 1 and oldest_waiting is not None and not hold_only:
            return _decide_overlap(now, open_runs, jobs_once, published, slots, since_start, cadence_minutes, head)
        for run in open_runs:
            jobs = jobs_once(run)
            if oldest_waiting is not None and superseded_pending(run, jobs, published):
                continue
            if (oldest_waiting is not None and retry_of(run, head)
                    and not retry_may_be_replaced(jobs) and only_open_holder(run)):
                skipped_retry = True
                continue
            # A finishing holder lets ONE run be promoted: only while no more loop runs are open than there are
            # slots (a retry of the head included; with one slot, no other loop run) and the holder still builds
            # nightly-next's head. A head past it means a promotion went through whose push run may not be listed
            # yet. A second promotion would get GitHub to replace the first one's pending nightly-next-one (a
            # cancelled nightly).
            may_handoff = (len(every_open) <= slots and (run.get("head_sha") or "").lower() == head.lower())
            if (watch.run_holds_group(run, jobs, now) and not leaving_slot(jobs)
                    and not (may_handoff and finishing(jobs))):
                busy_count += 1
                busy_run = run
                if busy_count >= slots or not can_share_slot_capacity(jobs):
                    building = (f"nightly-next run {run.get('html_url', run.get('id'))} is building "
                                f"{(run.get('head_sha') or head)[:12]}")
                    if busy_count < slots:
                        building += " (the slot may be shared or pending; a second pending run would replace it)"
                    break
        if busy_count and not building and oldest_waiting is None:
            # Nothing newer than nightly-next's head waits: a promotion would have nothing to build, the same
            # answer (and reason) as one slot gives.
            building = (f"nightly-next run {busy_run.get('html_url', busy_run.get('id'))} is building "
                        f"{(busy_run.get('head_sha') or head)[:12]}")
        elif (busy_count and not building and not hold_only and since_start is not None
              and since_start < signer_stagger(slots)):
            return False, (f"{busy_count} of {slots} nightly-next slots busy, and the newest build started "
                           f"{since_start:.0f} of {signer_stagger(slots):g} min ago; the next starts 1/{slots} of a "
                           "build after it, so the builds finish apart")
        elif busy_count and not building:
            due = "" if hold_only else cadence_wait(since_start, cadence_minutes)
            if due:
                return False, f"{busy_count} of {slots} nightly-next slots busy, and {due}"
            return True, f"{busy_count} of {slots} nightly-next slots busy; promoting the newest buildable commit now"
    due = (cadence_wait(since_start, cadence_minutes)
           if not building and oldest_waiting is not None and not hold_only else "")
    if due:
        return False, f"nothing holds the slot, but {due}"
    if not building and skipped_retry:
        return True, (f"the open run is a retry of nightly-next's head {head[:12]} and a newer commit waits; ignoring "
                      "the retry and promoting the newest buildable commit now")
    if not building:
        return True, f"nothing is building nightly-next ({head[:12]}); promoting the newest buildable commit now"
    if oldest_waiting is None:
        return False, f"{building}, and no feat-cmux-next commit waits after it"
    if hold_only:
        return False, (f"{building}; a dispatch for one commit waits for it too, or the promotion would get that run "
                       "superseded (it leaves its slot once nightly-next moves). Its finish ticks again")
    if since_start is not None and since_start < window_minutes:
        return False, (f"{building}, and the newest build started {since_start:.0f} of {window_minutes:g} min ago; "
                       "the next start, for the newest buildable commit, waits for it to finish")
    if slots > 1:
        return False, (f"{building}; every one of {slots} slots is taken or a run waits for one, so a promotion now "
                       "could get a pending run replaced. A build's finish ticks again and promotes the newest tip")
    return False, (f"{building}; nightly-next pushes share one concurrency group, so a promotion now would get "
                   "the run waiting on it cancelled. Its finish ticks again and promotes the newest tip")


# The split workflow's build jobs. A run builds with the split jobs only when one of them runs: a run whose
# nightly-next-one and nightly-next-build were both skipped (it left the slot, or its app was unchanged) builds
# nothing, yet its tail (the App Store shelf, about 16 min) kept it open, and read as split jobs it held every
# promotion: run 48981037488 of 7b67724ce skipped every build job at 13:45Z on 2026-12-12, its shelf ran to 14:01Z,
# and the ticks at 13:58Z and 14:01Z answered "builds with the split jobs" while 1fdbf569e waited to be promoted.
SPLIT_BUILD_JOBS = ("build-nightly-app", "build-sign-notarize-nightly")


def split_jobs(jobs: list[dict]) -> bool:
    """Whether a run builds with the split jobs (its nightly-next-one skipped and a split build job not skipped):
    those share the workflow-level push group, so a run beside it would only wait; the overlap rule keeps the old
    hold for it. A run whose build jobs were all skipped builds nothing and is no split-jobs run."""
    one = next((job for job in jobs if job.get("name") == ONE_JOB), None)
    if one is None or one.get("status") != "completed" or one.get("conclusion") != "skipped":
        return False
    return any(job.get("name") in SPLIT_BUILD_JOBS and job.get("conclusion") != "skipped" for job in jobs)


def repeat_builds(open_runs: list[dict], published) -> set:
    """Ids of open loop runs that build a commit already in the feed, or one an older open loop run builds too (a
    loop retry or a fill-idle candidate beside the first run of the same head). A retry after a failure has no older
    open run of its head, so it is no repeat."""
    seen, repeats = set(), set()
    for run in sorted(open_runs, key=lambda r: (str(r.get("created_at") or ""), r.get("id") or 0)):
        sha = (run.get("head_sha") or "").lower()
        if sha in published or sha in seen:
            repeats.add(run.get("id"))
        seen.add(sha)
    return repeats


def _decide_overlap(now, open_runs, jobs_once, published, slots, since_start, cadence_minutes, head) -> tuple[bool, str]:
    """The overlap rule (Leo, 2026-12-08: "OVERLAP NOW"), with two or more slots and a newer commit waiting: a newer
    buildable commit starts its run while earlier ones still build. Only builds that have started count against the
    slots (nightly-next-one running and not yet finishing). A run still in set-up, or whose nightly-next-one waits for
    its signer, holds no slot: it has started nothing, and when the newer run takes the same signer's group GitHub may
    replace that pending job, a queued older build superseded by a newer one (a started job is never cancelled:
    cancel-in-progress stays false and nothing here cancels). A repeat build (repeat_builds) holds no slot either, so
    a newer commit goes ahead of a second build of a head that is building or published. Spacing is OVERLAP_SPACING
    at most, not the one-slot cadence, and no signer stagger."""
    repeats = repeat_builds(open_runs, published)
    building, waiting_runs, repeat_runs = [], 0, 0
    for run in open_runs:
        jobs = jobs_once(run)
        if not watch.run_holds_group(run, jobs, now) or leaving_slot(jobs) or superseded_pending(run, jobs, published):
            continue
        if split_jobs(jobs):
            return False, (f"nightly-next run {run.get('html_url', run.get('id'))} builds with the split jobs, which "
                           "share one push group; a promotion now would only wait behind it")
        if run.get("id") in repeats:
            repeat_runs += 1
            continue
        one = slot_job(jobs)
        if one is None or one.get("status") != "in_progress":
            build = next((j for j in jobs if j.get("name") == BUILD_JOB and j.get("conclusion") != "skipped"), None)
            # A finished off-signer compile handing off to a queued/pending nightly-next-one already spent its build
            # budget and is about to sign and publish: keep its slot counted across the handoff gap.
            if (build is not None and build.get("status") == "completed" and build.get("conclusion") == "success"
                    and (one is None or one.get("status") != "completed")):
                building.append(run)
                continue
            waiting_runs += 1
            continue
        if one.get("name") == ONE_JOB and finishing(jobs):
            continue
        building.append(run)
    spacing = min(cadence_minutes, OVERLAP_SPACING_MINUTES) if cadence_minutes else 0
    note = "".join([f", {waiting_runs} not started" if waiting_runs else "",
                    f", {repeat_runs} repeat build(s) yield" if repeat_runs else ""])
    if len(building) >= slots:
        newest = building[-1]
        return False, (f"every one of {slots} slots is building (newest: nightly-next run "
                       f"{newest.get('html_url', newest.get('id'))} of {(newest.get('head_sha') or head)[:12]}){note}; "
                       "a build's end ticks again and promotes the newest tip")
    due = cadence_wait(since_start, spacing)
    if due:
        return False, f"{len(building)} of {slots} nightly-next slots building{note}, and {due}"
    return True, (f"{len(building)} of {slots} nightly-next slots building{note}; promoting the newest buildable "
                  "commit now beside them (overlap)")


def oldest_after(api, repo: str, head: str, tip: str):
    """The oldest feat-cmux-next commit after nightly-next's head, and when it landed (squash merges
    set the committer date at landing), from the compare API: no shallow checkout is involved.
    None when nothing waits (tip equals or is behind head). UNKNOWN when the gap cannot be read or
    head is not an ancestor of tip (a train commit): `decide` treats that as an old landing."""
    try:
        # Paginated, one commit a page: page 1 is the oldest commit after head. Unpaginated, the
        # API returns at most 250 commits ending at the newest, which misses the oldest landing
        # of a larger gap.
        data = api(f"repos/{repo}/compare/{head}...{tip}?per_page=1&page=1")
    except Exception as error:  # noqa: BLE001 - an unknown gap promotes
        print(f"::warning title=nightly-next rolling rule::could not compare {head[:12]}...{tip[:12]} ({error!r}); "
              "treating the oldest waiting landing as old")
        return UNKNOWN
    status = data.get("status")
    if status in ("identical", "behind"):
        return None
    commits = data.get("commits") or []
    if status != "ahead" or not commits:
        return UNKNOWN
    first = commits[0]
    try:
        return first["sha"], watch.parse_time(first["commit"]["committer"]["date"])
    except (KeyError, TypeError, ValueError):
        return UNKNOWN


def git_oldest_after(head: str, tip: str, git=None):
    """oldest_after from the tick's own checkout of feat-cmux-next (150 commits deep), no API read:
    None when nothing waits, (sha, committer date) of the oldest commit after head, or UNKNOWN when
    head is not an ancestor of tip and tip not one of head (a train commit), as the compare API
    reports those. Raises LookupError when head is not in this checkout (an older or a train head
    past the shallow history, or no checkout): the caller reads the compare API instead."""
    def run(*args: str) -> str:
        if git is not None:
            return git(*args)
        return subprocess.run(["git", *args], check=True, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=60).stdout

    try:
        run("cat-file", "-e", f"{head}^{{commit}}")
        run("cat-file", "-e", f"{tip}^{{commit}}")
    except (OSError, subprocess.SubprocessError) as error:
        raise LookupError(f"{head[:12]} or {tip[:12]} is not in this checkout") from error

    def ancestor(a: str, b: str) -> bool:
        try:
            run("merge-base", "--is-ancestor", a, b)
            return True
        except subprocess.CalledProcessError as error:
            if error.returncode == 1:
                return False
            raise LookupError(f"merge-base {a[:12]} {b[:12]} failed") from error
        except (OSError, subprocess.SubprocessError) as error:
            raise LookupError(f"merge-base {a[:12]} {b[:12]} failed") from error

    if head == tip or ancestor(tip, head):
        return None
    if not ancestor(head, tip):
        return UNKNOWN
    try:
        # A shallow checkout's boundary commits (their parents were not fetched) inside head..tip mean
        # the range may be missing older commits of a merged side history: the compare API answers.
        boundary = set()
        if run("rev-parse", "--is-shallow-repository").strip() == "true":
            path = Path(run("rev-parse", "--path-format=absolute", "--git-path", "shallow").strip())
            boundary = set(path.read_text(encoding="utf-8").split()) if path.is_file() else set()
        if boundary and boundary & set(run("rev-list", f"{head}..{tip}").split()):
            raise LookupError(f"the shallow checkout cuts history between {head[:12]} and {tip[:12]}")
    except (OSError, subprocess.SubprocessError) as error:
        raise LookupError(f"could not check the checkout's depth after {head[:12]}") from error
    try:
        # The oldest landing by committer date (squash merges set it at landing), not the first in
        # topological order: in a merge history a newer mainline commit can sort before an older
        # side-branch one.
        commits = []
        for line in run("log", "--format=%H %cI", f"{head}..{tip}").splitlines():
            sha, landed = line.split()
            commits.append((dt.datetime.fromisoformat(landed.replace("Z", "+00:00")), sha))
        landed, first = min(commits)
        return first, landed
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise LookupError(f"could not read the commits after {head[:12]}") from error


class GhRefused(subprocess.CalledProcessError):
    """A failed `gh api`, whose repr (the rolling rule's warnings) carries what gh said."""

    def __repr__(self) -> str:
        return f"gh api {self.cmd[-1]} exited {self.returncode}: {self.stderr}"


# GitHub's secondary limit (a 403 whose page links the Terms of Service) refuses every token for a while. Its docs
# ask for at least a minute before a retry; the tick waits that once per run, so the serialized tick group is held
# at most this long.
SECONDARY_WAIT_SECONDS = 60.0
SECONDARY_MARKERS = ("secondary rate limit", "terms of service", "abuse detection")
_secondary_waited = False


def secondary_limited(said: str) -> bool:
    lowered = (said or "").lower()
    return any(marker in lowered for marker in SECONDARY_MARKERS)


def public_get(path: str):
    """One unauthenticated GET of the public REST API. Its budget is the runner address's, apart from every
    token's, so a refusal that dried the job's token and the spare one does not cost the tick its answer."""
    import urllib.request
    request = urllib.request.Request(f"https://api.github.com/{path}", headers={
        "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "nightly-next-rolling-rule"})
    with urllib.request.urlopen(request, timeout=20) as answer:  # noqa: S310 - a fixed https host
        return json.loads(answer.read().decode("utf-8"))


# A bound on each gh api read: a read that hangs is a refused read (and goes on to the next token and the
# no-token read), never a tick that never decides.
GH_API_SECONDS = 60


def _read_on_tokens(path: str, env, run):
    """(answer, None) from the first token that reads `path`, else (None, (exit code, gh's last words))."""
    tokens = [None, env["SPARE_READ_TOKEN"]] if env.get("SPARE_READ_TOKEN") else [None]
    refused = (1, "")
    for index, token in enumerate(tokens):
        child = None if token is None else {**env, "GH_TOKEN": token}
        try:
            done = run(["gh", "api", path], capture_output=True, text=True, env=child, timeout=GH_API_SECONDS)
        except subprocess.TimeoutExpired:
            done = subprocess.CompletedProcess(["gh", "api", path], 124, "", f"gh api took more than {GH_API_SECONDS} s")
        if done.returncode == 0:
            if index:
                print(f"gh api {path.split('?')[0]}: the job's token was refused; read on the spare token")
            return json.loads(done.stdout), None
        refused = (done.returncode, " ".join((done.stderr or "").split())[-300:])
        if index + 1 < len(tokens):
            print(f"gh api {path.split('?')[0]} was refused ({refused[1]}); reading it on the spare token")
    return None, refused


def gh_api(path: str, env=None, run=subprocess.run, anonymous=None, sleep=None):
    """One `gh api` GET with the job's token. Refused, it goes out once more on SPARE_READ_TOKEN (a read-only
    App token with a budget of its own, the tick's), so a dry job token does not cost the tick its answer: ticks
    45118875109 and 45119653528 (2026-11-23 05:39 and 05:44Z) could not list the running builds while both
    builds' nightly-next-one had ended, and the promotion waited until 05:52.

    Refused there too, it goes out once with no token through `anonymous` (main passes public_get; the
    repository is public), whose budget is the runner address's. When gh's last words are GitHub's secondary
    limit, `sleep` (main passes time.sleep) waits SECONDARY_WAIT_SECONDS, once per process, and the reads go out
    one more time. Ticks 45700034320 to 45706304238 (2026-11-25 18:12 to 21:43Z) all waited on "could not read
    the running builds", a secondary-limit 403 on both tokens, and nightly-next sat at 4755643e for 3.5 h.
    A refusal carries gh's own words."""
    global _secondary_waited
    env = os.environ if env is None else env
    short = path.split('?')[0]
    for _attempt in range(2):
        answer, refused = _read_on_tokens(path, env, run)
        if refused is None:
            return answer
        code, said = refused
        if anonymous is not None:
            try:
                answer = anonymous(path)
            except Exception as error:  # noqa: BLE001 - the refusal below names the tokens' words
                print(f"gh api {short}: the tokens were refused ({said}); the read with no token failed too ({error!r})")
            else:
                print(f"gh api {short}: the tokens were refused ({said}); read with no token")
                return answer
        if sleep is None or _secondary_waited or not secondary_limited(said):
            break
        _secondary_waited = True
        wait = float(env.get("ROLLING_SECONDARY_WAIT_SECONDS") or SECONDARY_WAIT_SECONDS)
        print(f"gh api {short}: GitHub's secondary limit ({said}); waiting {wait:g} s once, then reading again")
        sleep(wait)
    raise GhRefused(code, ["gh", "api", path], "", said)


def production_api(path: str):
    """gh_api as the tick runs it: both tokens, then no token, then one secondary-limit wait."""
    import time
    return gh_api(path, anonymous=public_get, sleep=time.sleep)


def evaluate(now: dt.datetime, repo: str, tip: str, api=gh_api,
             window_minutes: float = WINDOW_MINUTES, ls_remote=None, local_gap=None,
             slots: int = SLOTS, cadence_minutes: float = CADENCE_MINUTES,
             fast_pass=None, diverged=None, hold_only: bool = False,
             workflow_only=None) -> tuple[bool, str]:
    """Read the head with `ls_remote` (main passes git ls-remote) and then the API, the rest
    through the API (the job's token), and decide. The gap to the tip comes from `local_gap`
    (main passes git_oldest_after, the tick's checkout) when it can answer, else the compare API.

    nightly-next's head unreadable: wait, with a warning. The rule's purpose is to coalesce, and
    the feed watch (every 10 minutes) dispatches a build for one commit, which promotes on it (hold_only), so
    a failed read here costs at most that backstop's delay and never a burst of builds. The run
    listing unreadable, or another read failing while a nightly-next push run created within
    RUN_LOOKBACK is not completed (or its creation is unreadable): wait, with a warning. That run
    may wait at the push slot, and a promotion would get GitHub to cancel its pending job. Any
    other failed read promotes, with a warning: the promotion ignores a request that moves nothing.

    hold_only (decide): an unreadable head or run listing promotes, with a warning, since this tick is
    itself the backstop those waits lean on."""
    head = None
    if ls_remote is not None:
        try:
            head = ls_remote(repo, "nightly-next")
        except Exception as error:  # noqa: BLE001 - the refs API below is the fallback
            print(f"git ls-remote nightly-next failed ({error!r}); reading it through the API")
    try:
        if head is None:
            head = api(f"repos/{repo}/git/ref/heads/nightly-next")["object"]["sha"]
    except Exception as error:  # noqa: BLE001
        if hold_only:
            print(f"::warning title=nightly-next rolling rule::could not read nightly-next ({error!r}); "
                  "a dispatch for one commit is the backstop, so promoting")
            return True, f"could not read nightly-next ({error!r}); a dispatch for one commit promotes"
        print(f"::warning title=nightly-next rolling rule::could not read nightly-next ({error!r}); "
              "waiting for the feed watch's backstop dispatch")
        return False, f"could not read nightly-next ({error!r}); the feed watch's backstop covers this"
    # The gap to the tip, from the tick's checkout when it can answer (no API read). Nothing after
    # nightly-next's head (the tip is on it already, which a finished build or the cron backstop
    # often finds) needs no promotion and none of the reads below: the request would stop at the
    # tip with "already on nightly-next".
    local = None
    if local_gap is not None:
        try:
            local = (local_gap(head, tip),)
        except LookupError as error:
            print(f"{error}; reading the gap to the tip through the compare API")
    if local == (None,):
        return False, f"nightly-next ({head[:12]}) already has the tip {tip[:12]}; nothing waits to be promoted"
    wf = _workflow_only_verdict(head, tip, local, workflow_only)
    if wf.workflow_only:
        return _evaluate_runs(now, repo, tip, head, local, api, window_minutes, slots, cadence_minutes,
                              diverged=diverged, hold_only=hold_only,
                              workflow_only=True, workflow_only_reason=wf.reason)
    # The fast pass: a safe fix waits a shorter even cadence; everything else below is unchanged.
    cadence_minutes, prefix = _fast_cadence(head, tip, local, fast_pass, cadence_minutes)
    go, reason = _evaluate_runs(now, repo, tip, head, local, api, window_minutes, slots, cadence_minutes,
                                diverged=diverged, hold_only=hold_only)
    return go, prefix + reason


def _workflow_only_verdict(head: str, tip: str, local, workflow_only) -> WorkflowOnlyVerdict:
    """Classify head..tip as workflow/release-tooling-only when the checkout holds the gap; fail closed."""
    if workflow_only is None or local is None:
        return WorkflowOnlyVerdict(False, "not checked")
    try:
        verdict = workflow_only(head, tip)
    except Exception as error:  # noqa: BLE001 - fail closed to normal app-build slot rules
        print(f"workflow-only: no: could not classify {head[:12]}..{tip[:12]} ({error!r})")
        return WorkflowOnlyVerdict(False, f"could not classify ({error!r})")
    print(f"workflow-only: {'yes' if verdict.workflow_only else 'no'}: {verdict.reason}")
    return verdict


def _fast_cadence(head: str, tip: str, local, fast_pass, cadence_minutes: float) -> tuple[float, str]:
    """The cadence for this gap, and a reason prefix when the fast pass shortens it. Only a gap this
    checkout holds is classified (local is not None); anything else keeps the cadence."""
    if fast_pass is None or local is None:
        return cadence_minutes, ""
    try:
        verdict = fast_pass(head, tip)
    except Exception as error:  # noqa: BLE001 - the fast pass only ever shortens a wait
        print(f"fast pass: no: could not classify {head[:12]}..{tip[:12]} ({error!r})")
        return cadence_minutes, ""
    print(f"fast pass: {'yes' if verdict.fast else 'no'}: {verdict.reason}")
    if not verdict.fast:
        return cadence_minutes, ""
    return min(cadence_minutes, fast_pass_rule.FAST_PASS_CADENCE_MINUTES), f"fast pass ({verdict.reason}); "


def _evaluate_runs(now, repo, tip, head, local, api, window_minutes, slots, cadence_minutes,
                   diverged=None, hold_only: bool = False,
                   workflow_only: bool = False, workflow_only_reason: str = "") -> tuple[bool, str]:
    """evaluate's reads of the running builds and its decision, once nightly-next's head is known."""
    base = f"repos/{repo}/actions/workflows/nightly.yml/runs?"
    if workflow_only:
        try:
            promotions = api(base + urllib.parse.urlencode(
                {"branch": "main", "event": "workflow_dispatch", "per_page": 10}))["workflow_runs"]
        except Exception as error:  # noqa: BLE001
            detail = f" ({workflow_only_reason})" if workflow_only_reason else ""
            why = (f"workflow-only deploy{detail}; could not read promotions ({error!r}); "
                   "promoting immediately without waiting for app-build slots")
            print(f"::warning title=nightly-next rolling rule::{why}")
            return True, why
        gap_val = local[0] if local is not None else oldest_after(api, repo, head, tip)
        return decide(now, head=head, head_runs=[], jobs_of=lambda _run: [], promotions=promotions,
                      oldest_waiting=gap_val, window_minutes=window_minutes, starts=[], slots=slots,
                      cadence_minutes=cadence_minutes, published=frozenset(), diverged=diverged,
                      hold_only=hold_only, workflow_only=True, workflow_only_reason=workflow_only_reason)
    try:
        # One listing of nightly-next's recent runs, kept to the push group's (pushes and the loop's
        # retry dispatches, watch.holds_push_group): its head's runs, and the newest start.
        listed = api(base + urllib.parse.urlencode({"branch": "nightly-next", "per_page": 50}))["workflow_runs"]
        recent = [run for run in listed if watch.holds_push_group(run)]
        published = {(run.get("head_sha") or "").lower() for run in listed
                     if run.get("status") == "completed" and run.get("conclusion") == "success"} - {""}
    except Exception as error:  # noqa: BLE001
        why = (f"could not read the running builds ({error!r}); a nightly-next push run created in the last "
               f"{RUN_LOOKBACK.total_seconds() / 3600:g} h can't be ruled out, and a promotion while one waits at the push "
               "slot gets it cancelled, so waiting for the next tick or the feed watch's backstop")
        if hold_only:
            why = f"could not read the running builds ({error!r}); a dispatch for one commit is the backstop, so promoting"
            print(f"::warning title=nightly-next rolling rule::{why}")
            return True, why
        print(f"::warning title=nightly-next rolling rule::{why}")
        return False, why
    # A start inside the window holds the next one whatever else can be read: a failed read
    # after this point never adds a build beside a start this young.
    since_start = youngest_start(now, recent, [])
    try:
        head_runs = [run for run in recent if (run.get("head_sha") or "").lower() == head.lower()]
        promotions = api(base + urllib.parse.urlencode(
            {"branch": "main", "event": "workflow_dispatch", "per_page": 10}))["workflow_runs"]

        def gap():
            return local[0] if local is not None else oldest_after(api, repo, head, tip)

        def jobs_of(run: dict) -> list[dict]:
            return api(f"repos/{repo}/actions/runs/{run['id']}/jobs?filter=latest&per_page=100")["jobs"]

        return decide(now, head=head, head_runs=head_runs, jobs_of=jobs_of, promotions=promotions,
                      oldest_waiting=gap(), window_minutes=window_minutes,
                      starts=recent, slots=slots, cadence_minutes=cadence_minutes, published=published,
                      diverged=diverged, hold_only=hold_only)
    except Exception as error:  # noqa: BLE001
        if since_start is not None and since_start < (PROMOTION_RACE_MINUTES if hold_only else window_minutes):
            print(f"::warning title=nightly-next rolling rule::could not read the running builds ({error!r}); "
                  f"a build started {since_start:.0f} min ago, so waiting")
            return False, (f"could not read the running builds ({error!r}); the newest build started "
                           f"{since_start:.0f} of {window_minutes:g} min ago, so waiting")
        due = "" if hold_only else cadence_wait(since_start, cadence_minutes)
        if due:
            print(f"::warning title=nightly-next rolling rule::could not read the running builds ({error!r}); {due}")
            return False, f"could not read the running builds ({error!r}); {due}"
        live = may_wait_at_slot(now, recent)
        if live:
            why = (f"could not read the running builds ({error!r}); {live}, and a promotion now would get it "
                   "cancelled, so waiting")
            print(f"::warning title=nightly-next rolling rule::{why}")
            return False, why
        print(f"::warning title=nightly-next rolling rule::could not read the running builds ({error!r}); promoting")
        return True, f"could not read the running builds ({error!r}); promoting"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--tip", required=True, help="the feat-cmux-next commit the tick checked out")
    parser.add_argument("--window-minutes", type=float, default=WINDOW_MINUTES)
    parser.add_argument("--cadence-minutes", type=float,
                        default=float(os.environ.get("NIGHTLY_NEXT_CADENCE_MINUTES") or CADENCE_MINUTES),
                        help="minimum minutes between build starts (default $NIGHTLY_NEXT_CADENCE_MINUTES, else 20; 0 is off)")
    parser.add_argument("--slots", default=os.environ.get("NIGHTLY_NEXT_SLOTS", ""),
                        help="signer slots (1 to 4; default $NIGHTLY_NEXT_SLOTS, else 1)")
    parser.add_argument("--hold-only", action="store_true",
                        help="a tick dispatched for one commit: only a running or starting build holds it")
    parser.add_argument("--now", default="", help="the clock the rule decides at, ISO 8601 (default the real one)")
    args = parser.parse_args(argv)
    slots = slots_from(args.slots)
    now = (dt.datetime.fromisoformat(args.now.replace("Z", "+00:00")) if args.now
           else dt.datetime.now(dt.timezone.utc))
    go, reason = evaluate(now, args.repo, args.tip, api=production_api,
                          window_minutes=args.window_minutes,
                          ls_remote=watch.ls_remote_sha, local_gap=git_oldest_after, slots=slots,
                          cadence_minutes=args.cadence_minutes, fast_pass=fast_pass_rule.evaluate,
                          diverged=git_diverged, hold_only=args.hold_only,
                          workflow_only=evaluate_workflow_only)
    print(f"rolling rule: {'promote' if go else 'wait'}: {reason}")
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        fast = "true" if reason.startswith("fast pass (") else "false"
        wf_flag = "true" if reason.startswith("workflow-only deploy") else "false"
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"go={'true' if go else 'false'}\nfast_pass={fast}\nworkflow_only={wf_flag}\nreason={reason}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
