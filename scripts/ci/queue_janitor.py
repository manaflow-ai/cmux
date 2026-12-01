#!/usr/bin/env python3
"""Cancel macOS runner demand that no longer buys anything.

Pull request macOS jobs share a few small runner pools (Blacksmith and
GitHub-hosted macOS 15 and 26). When one is saturated, every queued job on it
that nobody will read delays one that somebody will. This janitor looks at
in-flight Actions runs and cancels runs that are waste, in this priority
order. Stale pull request runs (b) are cancelled on every sweep; the other
categories only when the number of macOS jobs queued on a pool they hold
exceeds a threshold:

  a. push-triggered experiment workflows on ``exp/*`` branches;
  b. pull request runs whose PR is closed or merged, or whose head SHA is no
     longer the PR head (superseded);
  c. full-suite CI runs whose PR no longer carries the ``full-ci`` label, once
     a newer CI run for that PR is already waiting to replace them and the old
     run's compile admission is not mid-flight (ci.yml deliberately lets that
     compile finish so the queued run can reuse its product).
  d. CI runs whose required ``ci-status`` is already decided against them:
     ``macOS compile admission`` or an ``app-host unit tests`` shard has
     concluded ``failure``, so the ``macos``
     reusable-workflow call cannot report ``success`` or ``skipped`` and no
     later job can take that back, while sibling macOS jobs still hold the
     pool. Unlike (a)-(c) the run is current and its remaining output is still
     readable, so this category is ordered last and never touches a run whose
     diff changes what the failing shard does.

Draft pull requests are deliberately not a category: a draft can be an active
integration branch other work depends on, and ci.yml has no ready_for_review
trigger to replace a cancelled ci-status.

A pool is the set of macOS labels a job asked for. Outside (b), a run that only
waits on a pool that is not backed up is never cancelled: its output may still
be read, and cancelling it frees nothing anyone is waiting for. A stale pull
request run's output is never read, so it goes whatever the queue, unless
someone re-ran it or labelled the PR no-janitor; those wait for a backed-up
pool like the other categories. Outside (b), candidates are skipped once every
pool's projected queue is back under the threshold. Every category shares the
per-sweep cancel cap, and runs holding a backed-up pool are spent first. Main pushes, merge groups, scheduled and
dispatched runs on main, release/tag runs, nightly, and TestFlight/App Store
workflows are never candidates, whatever their state.

Everything that decides is a pure function over already-fetched JSON; the
GitHub client at the bottom only fetches and cancels.

Every sweep can also write what it saw per pool (``--pool-load``): queued and
running macOS jobs, the oldest queued job's age, and the queued jobs that
belong to release or nightly runs. ci-queue-janitor.yml uploads it as the
``macos-pool-load`` artifact, and pr_runner_pool.py reads the newest one to
pick a pull request run's pool (and, through it, e2e_runner_pool.py an E2E
run's) without listing every in-flight run's jobs itself.

An owned Mac pool (``glaeda-<class>-xcode-<version>``) is one more pool
here: stale pull request runs (b) on it are cancelled whatever its queue,
which frees minis, and the other categories only while it is backed up. With
CI_PR_POOL_OWNED on, the snapshot also carries each owned pool's
``committed`` machines: the owned machines each run holding it declared at
its peak (the jobs it placed there, not the whole run) in its
``macos-pool-persistent-<run>-<attempt>-<jobs>-<pool>`` marker, read with one
artifact listing per run that may hold one.

Orphaned runs are a separate pass (find_orphans): a job the runner scheduler
lost holds nothing on any pool, so that pass ignores the queue threshold,
has its own cap, and may end main schedules, nightly and TestFlight runs,
which the categories above never touch.

Concurrency holders are a third pass (find_concurrency_holders), Linux-only
workflows included: a pull request run parked `pending` behind its
concurrency group, whose holder is an older run of the same workflow and
branch at a superseded head with nothing able to run (every unfinished job
queued with no runner), gets that holder force-cancelled under its own cap.
cancel-in-progress has already cancelled such a holder, but an `if: always()`
job still queued keeps it in flight, so its group never frees. Any pull
request run parked over PARKED_ALERT_AGE is printed as an ::error::.
"""

from __future__ import annotations

import argparse
import dataclasses
import datetime as dt
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Collection, Iterable, Mapping, Sequence
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pr_runner_pool import MAX_PLACED_JOBS, MAX_RUN_JOBS  # noqa: E402
from pr_runner_pool import persistent as owned_pool  # noqa: E402
from pr_runner_pool import CAPABILITY_LABELS, pool_label, root_label, side_label  # noqa: E402
from pr_runner_pool import SIM_FIRST_CAPABILITY, sim_first  # noqa: E402
from pr_runner_pool import GitHub as PoolClient  # noqa: E402
import owned_warm_state  # noqa: E402
import starved_labels  # noqa: E402


API = "https://api.github.com"
DEFAULT_THRESHOLD = 6
DEFAULT_MAX_CANCELS = 10
MAX_RUN_PAGES = 3
MAX_JOB_PAGES = 3
GRAPHQL_BATCH = 25
# Who starts the owned-pool rescue's re-runs: GITHUB_TOKEN's actor, or the cmux-bot App
# (pr_runner_pool.RESCUE_ACTORS).
RESCUE_ACTORS = frozenset({"github-actions[bot]", "cmux-bot[bot]"})

# Statuses a run can hold runner demand in. `pending` is a run parked behind a
# concurrency group, which is how a label-triggered CI rerun waits.
IN_FLIGHT_RUN_STATUSES = ("queued", "in_progress", "pending")
QUEUED_JOB_STATUSES = frozenset({"queued", "waiting", "pending", "requested"})
RUNNING_JOB_STATUSES = frozenset({"in_progress"})

# A queued run this old is a ghost the Actions backend never scheduled, not
# demand. Skip fetching its jobs every sweep.
GHOST_QUEUED_RUN_AGE = dt.timedelta(hours=24)

# Orphans (see find_orphans): a job still `queued` with no runner this long
# after it was created, on a pool that has since served a newer job. The
# default is several times the worst real pool wait measured on 2026-09-23 (a
# 26-minute median on the most backed-up macOS 15 pool, a 45-minute outlier).
DEFAULT_ORPHAN_MINUTES = 120
MIN_ORPHAN_MINUTES = 30
# A ghost still queued this long has been offered to cancel and force-cancel
# many times over: the rotation below reaches every ghost within a few hours.
# What is left is on GitHub's side (the 2026-09-13 set answers 409 to both),
# so it is reported once, as a count, and no longer costs calls every sweep.
GHOST_GIVE_UP_AGE = dt.timedelta(hours=72)
# Orphans burn no runner time, so relieving them is never urgent: a small cap
# of their own keeps them from spending the backlog cap and bounds the calls
# a sweep spends on runs GitHub refuses to cancel.
DEFAULT_MAX_ORPHAN_CANCELS = 5
MAX_ORPHAN_CANCELS_LIMIT = 10
# Concurrency holders (find_concurrency_holders): a pull request run `pending` this long behind its concurrency
# group, held by an older run of the same workflow and branch at a superseded head whose only unfinished jobs have
# sat `queued` with no runner HOLDER_JOB_WAIT. On 2026-11-18 cancel-in-progress cancelled such runs (web-validation's
# gate is `if: always()`, so its cancelled run still queued that job, on the GitHub-hosted label its pre-fix
# workflow named), GitHub never served the label, and each run held its group: 453 runs sat `pending` with no jobs
# (168 of them Web validation, the oldest since 11-17 23:50Z), so merge_hold refused cmux#45922 and #45929 for hours.
# A plain cancel was already applied by the concurrency group; only force-cancel ends such a run.
HOLDER_PENDING_AGE = dt.timedelta(minutes=10)
HOLDER_JOB_WAIT = dt.timedelta(minutes=10)
DEFAULT_MAX_HOLDER_CANCELS = 20
MAX_HOLDER_CANCELS_LIMIT = 25
# One branch listing and at most one job listing per parked run, oldest parked first.
MAX_HOLDER_LOOKUPS = 25
# A pull request run parked this long is annotated as an error on the sweep, whether or not a holder was found.
PARKED_ALERT_AGE = dt.timedelta(minutes=20)
# Linux-only workflows (linux_only_workflow_paths) hold no macOS pool, so the backlog pass never reads their jobs. Their
# lost assignments still clog the Linux labels: 2026-11-18, ubuntu-24.04 held 2,399 queued jobs, the oldest 20 h,
# while newer jobs there started, and no sweep saw them. The Linux orphan pass reads the jobs of the oldest such runs
# past the orphan age, LINUX_JOB_READS runs a sweep (one job listing each, up to MAX_JOB_PAGES calls), and cancels
# their lost assignments under its own cap, with find_orphans' evidence and orphan_protected_reason's protections
# unchanged. A protected run's jobs are never read; the summary counts those runs.
DEFAULT_LINUX_JOB_READS = 30
LINUX_JOB_READS_LIMIT = 60
DEFAULT_MAX_LINUX_ORPHAN_CANCELS = 40
MAX_LINUX_ORPHAN_CANCELS_LIMIT = 40
# What bounds the Linux cap: a cancel costs up to ORPHAN_CANCEL_CALLS requests (cancel, recheck, force-cancel), and the
# Linux cancels never take the token's core budget below LINUX_CANCEL_BUDGET_FLOOR, which every other user of the
# cmux-bot App's 12,500 an hour shares (linux_cancel_cap). At 40 a sweep and about 6 sweeps an hour, a 2,500 backlog
# drains in about 10 h instead of 21 h at 20.
ORPHAN_CANCEL_CALLS = 3
LINUX_CANCEL_BUDGET_FLOOR = 2000
# The run list is newest first and stops at MAX_RUN_PAGES, so at a backlog of thousands the oldest runs, the likely
# orphans, were never listed. One more listing per OLD_RUN_STATUSES, created before the orphan age, reads its LAST
# pages (old_runs). in_progress too: a run whose other jobs finished is in_progress while its lost job waits, and the
# 2026-11-18 dry run 44279689050 read 30 queued Linux runs, found 0 orphans and left a 22 h tail. These runs join
# only the orphan search; no other pass reads their jobs.
OLD_RUN_PAGES = 3
OLD_RUN_STATUSES = ("queued", "in_progress")
BAND_NARROWINGS = 3
RUN_LIST_RESULT_CAP = 1000  # GitHub answers a filtered run list up to this many results
# How long to let a cancel settle before checking whether it took.
ORPHAN_RECHECK_SECONDS = 20
# An orphan is never cancelled from a release pipeline or the merge queue: a
# human should look at a release that stopped halfway, and the merge queue
# already times out its own checks.
ORPHAN_PROTECTED_EVENTS = frozenset({"release", "merge_group"})
ORPHAN_PROTECTED_WORKFLOW = re.compile(r"release|publish|notar", re.IGNORECASE)

EXPERIMENT_BRANCH_PREFIXES = ("exp/",)
CI_WORKFLOW_PATH = ".github/workflows/ci.yml"
FULL_SUITE_LABEL = "full-ci"
COMPILE_ONLY_POLICY = "compile-only"
COMPILE_ADMISSION_JOB = re.compile(r"(^|/ )macOS compile admission$")

CATEGORY_ORDER = ("experiment", "stale-pr", "label-dropped", "doomed")

# The jobs whose failure decides ci-status. The reusable-call prefix makes the
# API name "macos / Shell regressions" (ci-macos.yml cli-product-tests), so
# match on the substring. A failed compile admission fails the same `macos`
# call before cli-product-tests starts.
DOOMED_JOB_NAME = "Shell regressions"


def decides_ci_status(name: str) -> bool:
    return DOOMED_JOB_NAME in name or bool(COMPILE_ADMISSION_JOB.search(name))

# How long a deciding failure must have stood before the run is a candidate, so a
# run that just turned red keeps its siblings while someone looks at it.
DOOMED_GRACE = dt.timedelta(minutes=10)

# The deciding jobs' own inputs: the workload entrypoints, the scripts that
# compile, ship and restore the compiled product, and the workflow that defines
# the jobs. A run that changes any of these is an attempt to change what those
# jobs do, and its remaining jobs are the result someone is waiting for.
# Product sources are deliberately absent: nearly every pull request changes
# them, and a set matching every pull request is not a rule.
# JANITOR_OPT_OUT_LABEL covers a fix that lives only there.
DOOMED_INPUT_PREFIXES = ("scripts/ci/workloads/",)
DOOMED_INPUT_MARKERS = ("app-host", "app_host")
DOOMED_INPUT_FILES = (
    ".github/workflows/ci-macos.yml",
)
JANITOR_OPT_OUT_LABEL = "no-janitor"

PROTECTED_EVENTS = frozenset({"merge_group", "release", "create", "delete", "deployment", "deployment_status"})
MAIN_ONLY_EVENTS = frozenset({"schedule", "workflow_dispatch", "repository_dispatch"})
PROTECTED_WORKFLOW = re.compile(r"release|nightly|testflight|app[-_ ]?store|appstore|publish|notar", re.IGNORECASE)
TAG_LIKE_REF = re.compile(r"^(v\d|cmux-tui-v\d|.*-v\d+\.\d+)")

UTC = dt.timezone.utc


# ---------------------------------------------------------------------------
# Pure helpers
# ---------------------------------------------------------------------------


def parse_time(value: str | None) -> dt.datetime | None:
    if not value:
        return None
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def format_age(delta: dt.timedelta | None) -> str:
    if delta is None:
        return "-"
    minutes = max(0, int(delta.total_seconds() // 60))
    if minutes < 60:
        return f"{minutes}m"
    return f"{minutes // 60}h{minutes % 60:02d}m"


def is_delivery_run(run: Mapping[str, Any]) -> bool:
    """Delivery protection is shared by backlog and orphan cleanup."""
    path = str(run.get("path") or "")
    delivery = ("nightly" in path.lower() or "promote" in path.lower() or
                path.endswith("cmux-next-dev-daily.yml") or
                path.endswith("cmux-next-dev-daily-dispatch.yml") or
                any(str(run.get(key) or "").startswith("cmux NEXT DEV daily · ")
                    for key in ("name", "display_title")))
    return delivery and run.get("event") not in {"pull_request", "pull_request_target", "merge_group"}


def protected_reason(run: Mapping[str, Any]) -> str | None:
    """Why a run must never be cancelled, or None when policy may look at it."""
    event = run.get("event") or ""
    branch = run.get("head_branch") or ""
    haystack = " ".join(str(run.get(key) or "") for key in ("name", "path"))
    if not event or not branch:
        return "missing event or branch"
    if event in PROTECTED_EVENTS:
        return f"{event} event"
    if event == "push" and (branch == "main" or branch.startswith("rc/")):
        return f"push to {branch}"
    if event in MAIN_ONLY_EVENTS and branch == "main":
        return f"{event} on main"
    if TAG_LIKE_REF.match(branch):
        return f"tag-like ref {branch}"
    if is_delivery_run(run):
        return "nightly/DEV/promote delivery workflow"
    if PROTECTED_WORKFLOW.search(haystack):
        return "release/nightly/TestFlight/App Store workflow"
    return None


def workflow_may_use_macos(text: str) -> bool:
    """False only when a workflow file cannot schedule a macOS job.

    Reusable workflows are followed by the text check on the caller: any
    workflow that calls a local reusable workflow is treated as macOS-capable.
    """
    lowered = text.lower()
    return "macos" in lowered or "uses: ./.github/workflows/" in lowered


def linux_only_workflow_paths(workflows_dir: Path) -> frozenset[str]:
    """Workflow paths on the default branch that never run macOS jobs."""
    paths = set()
    if not workflows_dir.is_dir():
        return frozenset()
    for path in sorted(workflows_dir.glob("*.y*ml")):
        try:
            text = path.read_text(encoding="utf-8")
        except OSError:
            continue
        if not workflow_may_use_macos(text):
            paths.add(f".github/workflows/{path.name}")
    return frozenset(paths)


def stamp(moment: dt.datetime) -> str:
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def linux_orphan_reads(
    runs: Sequence[Mapping[str, Any]],
    linux_only_paths: frozenset[str],
    *,
    min_age: dt.timedelta,
    budget: int,
    now: dt.datetime,
    also: Collection[int] = (),
) -> list[Mapping[str, Any]]:
    """The runs whose jobs the Linux orphan pass reads: Linux-only, or in ALSO (listed only by old_runs, so no other
    pass reads their jobs), in flight, older than MIN_AGE, not protected, oldest first, at most BUDGET. A younger one
    cannot hold an orphan; a protected one would only be reported. A queued run past GHOST_QUEUED_RUN_AGE is never
    read (find_orphans takes it from the listing alone), and the band below that age goes first: dry run 44288789127
    spent its 30 reads on runs up to 27 days old holding nothing queued, every sweep the same ones."""
    picked = []
    for run in runs:
        created = parse_time(run.get("created_at"))
        if ((run.get("path") in linux_only_paths or run["id"] in also) and run.get("status") in IN_FLIGHT_RUN_STATUSES
                and created is not None and now - created >= min_age and orphan_protected_reason(run) is None
                and not (run.get("status") == "queued" and now - created >= GHOST_QUEUED_RUN_AGE)):
            picked.append((now - created >= GHOST_QUEUED_RUN_AGE, created, run["id"], run))
    return [item[-1] for item in sorted(picked, key=lambda item: item[:3])[:budget]]


def linux_protected_runs(runs: Sequence[Mapping[str, Any]], linux_only_paths: frozenset[str],
                         *, min_age: dt.timedelta, now: dt.datetime) -> list[Mapping[str, Any]]:
    """The in-flight Linux-only runs past MIN_AGE that orphan_protected_reason keeps: their jobs are never read, so a
    dry run lists them here instead of among the skipped orphans."""
    return [run for run in runs
            if run.get("path") in linux_only_paths and run.get("status") in IN_FLIGHT_RUN_STATUSES
            and (created := parse_time(run.get("created_at"))) is not None and now - created >= min_age
            and orphan_protected_reason(run) is not None]


def needs_jobs(run: Mapping[str, Any], linux_only_paths: frozenset[str], now: dt.datetime) -> bool:
    """Whether a run's jobs are worth one API call this sweep."""
    if run.get("path") in linux_only_paths:
        return False
    if run.get("event") in PROTECTED_EVENTS - {"merge_group"}:
        # Deployment/tag bookkeeping never holds pool capacity worth counting.
        return False
    created = parse_time(run.get("created_at"))
    if run.get("status") == "queued" and created and now - created > GHOST_QUEUED_RUN_AGE:
        return False
    return True


def owned_label(job: Mapping[str, Any]) -> str | None:
    """The owned Mac pool a job asked for (glaeda-<class>-xcode-<version>), which names no macOS."""
    return next((str(label) for label in job.get("labels") or () if owned_pool(str(label))), None)


def sim_first_label(job: Mapping[str, Any]) -> str | None:
    """glaeda's sim-first label (pr_runner_pool.SIM_FIRST_LABEL) a simulator job asked for alone, if any."""
    return next((str(label) for label in job.get("labels") or () if sim_first(str(label))), None)


def is_macos_job(job: Mapping[str, Any]) -> bool:
    return (bool(owned_label(job)) or bool(sim_first_label(job))
            or any("macos" in str(label).lower() for label in job.get("labels") or ()))


def runner_pool(job: Mapping[str, Any]) -> str:
    """The pool a macOS job waits on: its owned pool label or sim-first label, else the macOS labels it asked for."""
    owned = owned_label(job) or sim_first_label(job)
    if owned:
        return owned
    labels = sorted({str(label).lower() for label in job.get("labels") or () if "macos" in str(label).lower()})
    return ",".join(labels)


def capabilities(job: Mapping[str, Any]) -> tuple[str, ...]:
    """The capability labels (pr_runner_pool.CAPABILITY_LABELS) an owned job asked for beside its pool.

    A job on the sim-first label holds its mini's simulator as a glaeda-ios-sim simulator job does, so
    it counts toward that label (SIM_FIRST_CAPABILITY) and ios_runner_pool.py's snapshot path sees it.
    """
    if sim_first_label(job):
        return (SIM_FIRST_CAPABILITY,)
    if not owned_label(job):
        return ()
    return tuple(label for label in CAPABILITY_LABELS if label in {str(item) for item in job.get("labels") or ()})


def counted_pools(pool: str) -> tuple[str, ...]:
    """The pools a job on `pool` counts toward: an owned pool's root runners are its machines too."""
    return (pool, pool_label(pool)) if pool_label(pool) != pool else (pool,)


def marker_peaks(marker: tuple[str, int, int], owned_jobs: Sequence[Mapping[str, Any]]) -> list[tuple[str, int]]:
    """The peak a run's marker reserves on each pool it counts toward.

    ci.yml's marker names the pool label and every owned machine the run
    placed, root jobs and side lanes alike. Its root jobs' share is that peak
    less the jobs it put on the pool label itself or on its side label (the
    side lanes, which start beside admission and take the side label when
    the picker named one); a side lane not listed yet only reserves more.
    An E2E marker names the root label when the run took one, which is also
    one of the pool's machines.
    """
    pool, peak = marker[0], marker[1]
    if pool_label(pool) != pool:
        return [(pool, peak), (pool_label(pool), peak)]
    side = sum(1 for job in owned_jobs if owned_label(job) in (pool, side_label(pool)))
    return [(pool, peak)] + ([(root_label(pool), peak - side)] if root_label(pool) and peak > side else [])


@dataclasses.dataclass(frozen=True)
class MacosUsage:
    queued: int = 0
    running: int = 0
    oldest_queued_at: dt.datetime | None = None
    compile_admission_running: bool = False
    # The compile admission or app-host shard whose failure decided ci-status,
    # and when it landed.
    # Read from the same pass over the run's jobs, at no extra API cost.
    decided_by: str | None = None
    decided_at: dt.datetime | None = None
    # Queued plus running macOS jobs, per runner pool.
    held_by_pool: Mapping[str, int] = dataclasses.field(default_factory=dict)
    queued_by_pool: Mapping[str, int] = dataclasses.field(default_factory=dict)

    @property
    def held(self) -> int:
        return self.queued + self.running


def macos_usage(jobs: Iterable[Mapping[str, Any]]) -> MacosUsage:
    queued = running = 0
    oldest: dt.datetime | None = None
    compiling = False
    decided_by: str | None = None
    decided_at: dt.datetime | None = None
    undated_failure = False
    held_by_pool: dict[str, int] = {}
    queued_by_pool: dict[str, int] = {}
    for job in jobs:
        if not is_macos_job(job):
            continue
        status = job.get("status")
        name = job.get("name") or ""
        if status in QUEUED_JOB_STATUSES or status in RUNNING_JOB_STATUSES:
            for pool in counted_pools(runner_pool(job)):
                held_by_pool[pool] = held_by_pool.get(pool, 0) + 1
                if status in QUEUED_JOB_STATUSES:
                    queued_by_pool[pool] = queued_by_pool.get(pool, 0) + 1
        if status in QUEUED_JOB_STATUSES:
            queued += 1
            created = parse_time(job.get("created_at"))
            if created and (oldest is None or created < oldest):
                oldest = created
        elif status in RUNNING_JOB_STATUSES:
            running += 1
            if COMPILE_ADMISSION_JOB.search(name):
                compiling = True
        elif status == "completed" and decides_ci_status(name):
            # Job conclusion, never step conclusion: a job whose only failed
            # steps carry continue-on-error concludes `success`, so reading the
            # job already excludes tolerated failures.
            if job.get("conclusion") != "failure":
                continue
            finished = parse_time(job.get("completed_at"))
            if finished is None:
                undated_failure = True
            elif decided_at is None or finished < decided_at:
                decided_by, decided_at = name, finished
    if undated_failure:
        # A failure we cannot time cannot clear the grace window; fail closed.
        decided_by = decided_at = None
    return MacosUsage(queued, running, oldest, compiling, decided_by, decided_at, held_by_pool, queued_by_pool)


# Workflows whose queued macOS jobs a pull request must not take a pool from.
# Match the workflow path only.  CI run names include routing metadata such as
# ``release=arm64``; looking at the combined name and path made every ordinary
# pull-request run look like a release reservation.
# app-ffi-release.yml's one macOS job, the xcframework build, is the release every app build links: until it
# publishes, feat-cmux-next is red on "Check the app FFI pin". On 2026-11-10 run 42833220418's build queued 66
# minutes on blacksmith-6vcpu-macos-26 behind pull request jobs (14:21 to 15:27Z), and the base stayed red 5 h 14
# min. Its queued build reserves the label as a nightly's does.
# cmux-next-fast-tier-seed.yml seeds the fast-tier build cache every PR's fast tier restores; its key carries the
# Package.swift/Package.resolved digest, so after an input change every PR builds cold until the seed lands. On
# 2026-11-28 seed run 46139555693 queued 65 minutes on blacksmith-6vcpu-macos-26 behind PR jobs (11:22 to 12:27Z)
# while those PR builds ran cold (about 38 minutes each). Its queued seed reserves the label as a nightly's does.
RESERVED_POOL_WORKFLOW = re.compile(
    r"(?:^|/)(?:release|nightly|app-ffi-release|cmux-next-fast-tier-seed)\.yml$", re.IGNORECASE
)
POOL_QUEUED_JOB_STATUSES = QUEUED_JOB_STATUSES - {"waiting"}
POOL_LOAD_VERSION = 1
# Environment variable -> snapshot settings key, for pr_runner_pool.py.
POOL_SETTINGS_ENV = {
    "PR_POOL_LANE": "lane",
    "PR_POOL_OVERFLOW": "overflow",
    "PR_POOL_ORDER": "order",
    "PR_POOL_MAX_QUEUED": "max_queued",
    "PR_POOL_QUEUE_ROUNDS": "queue_rounds",
}


MAX_ARTIFACT_PAGES = 5
# ci.yml's `changes` job uploads this marker when the picker chose an owned
# pool: macos-pool-persistent-<run>-<attempt>-<jobs>p<placed>-<pool>, where
# <jobs> is the machines held at peak and <placed> the owned jobs placed
# (post-admission jobs reuse admission's machine, so placed can exceed jobs).
# The dispatch markers, and ones uploaded before `p<placed>`, omit it.
# workflow_dispatch workflows whose runner job may pick an owned pool and upload it.
OWNED_DISPATCH_WORKFLOWS = ("/test-ios.yml", "/ios-screenshots.yml", "/cmux-next-ios-kit.yml", "/iroh-release-gate.yml")
OWNED_MARKER = re.compile(r"macos-pool-persistent-(?P<run>[0-9]+)-(?P<attempt>[0-9]+)-(?P<jobs>[0-9]+)"
                          r"(?:p(?P<placed>[0-9]+))?-(?P<pool>.+)")


def owned_marker(run: Mapping[str, Any], names: Iterable[str]) -> tuple[str, int, int] | None:
    """(pool, peak jobs, placed jobs) from the newest owned-pool marker up to this attempt, or None.

    A re-run of failed jobs does not re-run the picker, so it holds the pool of the attempt that last
    picked. A marker without a placed count places as many jobs as its peak.
    """
    best: tuple[int, str, int, int] | None = None
    for name in names:
        match = OWNED_MARKER.fullmatch(str(name))
        if (match and int(match["run"]) == run.get("id") and int(match["attempt"]) <= (run.get("run_attempt") or 1)
                and owned_pool(match["pool"]) and (best is None or int(match["attempt"]) > best[0])):
            peak = min(int(match["jobs"]), MAX_RUN_JOBS)
            placed = min(int(match["placed"]), MAX_PLACED_JOBS) if match["placed"] is not None else peak
            best = int(match["attempt"]), match["pool"], peak, placed
    return best[1:] if best else None


def capability_marker(run: Mapping[str, Any], names: Iterable[str]) -> tuple[str, int] | None:
    """(capability label, peak jobs) from this attempt's capability marker, or None.

    ios_runner_pool.py's runner job uploads it beside the pool marker, in the
    same shape with a capability label (glaeda-ios-sim) for the pool: the
    simulator jobs the run will hold at its peak, before they exist.
    """
    for name in names:
        match = OWNED_MARKER.fullmatch(str(name))
        if (match and int(match["run"]) == run.get("id") and int(match["attempt"]) == (run.get("run_attempt") or 1)
                and match["pool"] in CAPABILITY_LABELS):
            return match["pool"], min(int(match["jobs"]), MAX_RUN_JOBS)
    return None


def may_hold_owned_pool(run: Mapping[str, Any], jobs: Sequence[Mapping[str, Any]]) -> bool:
    """A run whose marker is worth an artifact listing: it may hold an owned pool.

    Only attempts 1 and 2 (pr_runner_pool.LAST_OWNED_ATTEMPT) of a
    same-repository pull request run of CI, of main's full-suite dispatch of
    CI (pr_runner_pool.py routes it too), or of an iOS or Iroh release gate
    dispatch (the runner job of test-ios.yml, ios-screenshots.yml and
    iroh-release-gate.yml uploads the same marker), can: a full re-run picks
    again like attempt 1 and publishes its own marker, and a re-run of failed
    jobs publishes none, costing one listing.
    A pull request run's re-run someone other than the rescue bot (RESCUE_ACTORS)
    started follows a code failure and picks like attempt 1
    (pr_runner_pool.host_fault_retry()), so any attempt of it can too; the
    bot's later attempts never hold one. Its other macOS jobs say nothing:
    swift-package-tests usually runs on a Blacksmith pool beside a run on an
    owned one (only a run that builds no Release helper places it there).
    """
    path = str(run.get("path") or "")
    code_retry = (run.get("event") == "pull_request" and path.endswith("/ci.yml")
                  and str((run.get("triggering_actor") or {}).get("login") or "") not in RESCUE_ACTORS)
    if (run.get("run_attempt") or 1) > 2 and not code_retry:
        return False
    if (run.get("head_repository") or {}).get("id") != (run.get("repository") or {}).get("id"):
        return False
    if run.get("event") == "workflow_dispatch":
        return path.endswith(OWNED_DISPATCH_WORKFLOWS) or (
            path.endswith("/ci.yml") and run.get("head_branch") == "main")
    return ((run.get("event") == "pull_request" and (path.endswith("/ci.yml") or path.endswith("/cmux-next-ios-kit.yml"))) or
            (run.get("event") == "push" and path.endswith("/cmux-next-ios-kit.yml")))


def marker_may_exist(run: Mapping[str, Any], jobs: Sequence[Mapping[str, Any]]) -> bool:
    """Whether an owned-pool marker can exist yet, so listing the run's artifacts could find one.

    One of the run's own jobs uploads the marker (ci.yml's `changes`, the
    runner job of the dispatch workflows). A first attempt whose jobs have
    not left the queue has therefore uploaded nothing. A later attempt may
    hold an earlier attempt's marker (owned_marker()), and a listing cut off
    at MAX_JOB_PAGES may hide a started job, so both are still listed. Queued
    pull request runs make up much of a backed-up sweep, and each skipped
    listing saves one API request per sweep.
    """
    if (run.get("run_attempt") or 1) > 1 or len(jobs) >= MAX_JOB_PAGES * 100:
        return True
    return any(job.get("status") not in QUEUED_JOB_STATUSES for job in jobs)


def pool_load_snapshot(
    runs: Sequence[Mapping[str, Any]],
    jobs_by_run: Mapping[int, Sequence[Mapping[str, Any]]],
    *,
    now: dt.datetime,
    settings: Mapping[str, str] | None = None,
    markers: Mapping[int, tuple[str, int, int]] | None = None,
    capability_markers: Mapping[int, tuple[str, int]] | None = None,
) -> dict[str, Any]:
    """Per-pool macOS demand from the jobs this sweep already listed.

    A pool is a job's single runner label when it asked for one, which is
    every Blacksmith job, so pr_runner_pool.py can look a label up directly.
    Only jobs waiting for a runner count as queued; a `waiting` job is held
    by an environment approval and asks no pool for anything yet.
    `reserved_queued` counts the queued jobs of release and nightly runs; it
    is what tells a pull request to stay off a pool those runs are waiting on.
    `settings` carries the pool-choice repository variables, which a fork
    pull request's run cannot read itself.

    A job on an owned pool (`glaeda-<class>-xcode-<version>`) is keyed by
    that label (runner_pool); its counts are how pr_runner_pool.py knows how
    many of the pool's machines are taken. An owned pool also gets
    `committed`: for each run holding it, the larger of the jobs seen there
    and the peak its marker declares (`markers`, run id -> (pool, jobs, placed)), so
    a run whose later jobs do not exist yet still counts them. A job on an
    owned pool's root runners (`glaeda-root-...`) counts toward both the root
    label and the pool (counted_pools()), and so does its run's marker
    (marker_peaks()), so the picker reads free root runners and free machines
    from one snapshot.

    A job that also asked for a capability label (glaeda-ios-sim, see
    capabilities()) counts toward that label as well, and a run's capability
    marker (`capability_markers`, run id -> (label, jobs)) sets its
    `committed` the same way, so ios_runner_pool.py reads the simulator
    machines taken. Every job carrying the label counts, whether it holds a
    simulator or not, so the count errs toward Blacksmith.
    """
    pools: dict[str, dict[str, Any]] = {}
    oldest: dict[str, dt.datetime] = {}
    committed: dict[str, int] = {}
    for run in runs:
        reserved = bool(RESERVED_POOL_WORKFLOW.search(str(run.get("path") or "")))
        seen: dict[str, int] = {}
        for job in jobs_by_run.get(run.get("id"), ()):
            if is_macos_job(job) and (owned_label(job) or sim_first_label(job)) and job.get("status") in (
                    POOL_QUEUED_JOB_STATUSES | RUNNING_JOB_STATUSES):
                for label in (*counted_pools(runner_pool(job)), *capabilities(job)):
                    seen[label] = seen.get(label, 0) + 1
        marker = (markers or {}).get(run.get("id"))
        # A run whose owned jobs all finished holds no owned machine, even while
        # its Blacksmith jobs (per-job placement) keep it in flight. Shard jobs
        # exist only after admission finishes, so the marker keeps reserving its
        # peak until as many owned jobs as it placed have completed (more than
        # its peak when the jobs after admission reuse admission's machine).
        owned_jobs = [job for job in jobs_by_run.get(run.get("id"), ()) if is_macos_job(job) and owned_label(job)]
        done = sum(1 for job in owned_jobs if job.get("status") == "completed")
        released = (bool(owned_jobs) and done == len(owned_jobs)
                    and (not marker or done >= marker[2]))
        if marker and run.get("status") != "completed" and not released:
            for label, peak in marker_peaks(marker, owned_jobs):
                seen[label] = max(seen.get(label, 0), peak)
        capability = (capability_markers or {}).get(run.get("id"))
        if capability and run.get("status") != "completed":
            label, peak = capability
            # Owned pool jobs with the label, and simulator jobs on the sim-first label.
            carrying = [job for job in jobs_by_run.get(run.get("id"), ())
                        if is_macos_job(job) and label in capabilities(job)]
            finished = sum(1 for job in carrying if job.get("status") == "completed")
            # Released once as many of its capability jobs finished as it declared.
            if not (carrying and finished == len(carrying) and finished >= peak):
                seen[label] = max(seen.get(label, 0), peak)
        for label, count in seen.items():
            committed[label] = committed.get(label, 0) + count
        for job in jobs_by_run.get(run.get("id"), ()):
            if not is_macos_job(job):
                continue
            status = job.get("status")
            if status not in POOL_QUEUED_JOB_STATUSES and status not in RUNNING_JOB_STATUSES:
                continue
            for pool in (*counted_pools(runner_pool(job)), *capabilities(job)):
                entry = pools.setdefault(pool, {"queued": 0, "running": 0, "reserved_queued": 0,
                                                "oldest_queued_minutes": 0})
                if status in RUNNING_JOB_STATUSES:
                    entry["running"] += 1
                    continue
                entry["queued"] += 1
                if reserved:
                    entry["reserved_queued"] += 1
                created = parse_time(job.get("created_at"))
                if created and (pool not in oldest or created < oldest[pool]):
                    oldest[pool] = created
    for pool, created in oldest.items():
        pools[pool]["oldest_queued_minutes"] = max(0, int((now - created).total_seconds() // 60))
    # Which job each owned runner is running and since when: pr_runner_pool.py's warm routing
    # estimates a busy warm runner's wait from it (warm_distance.remaining_seconds()).
    running: dict[str, dict[str, str]] = {}
    for run in runs:
        for job in jobs_by_run.get(run.get("id"), ()):
            if job.get("status") in RUNNING_JOB_STATUSES and job.get("runner_name") and owned_label(job):
                running[str(job["runner_name"])] = {"job": str(job.get("name") or ""),
                                                    "started_at": str(job.get("started_at") or "")}
    for pool, count in committed.items():
        pools.setdefault(pool, {"queued": 0, "running": 0, "reserved_queued": 0,
                                "oldest_queued_minutes": 0})["committed"] = count
    return {
        "version": POOL_LOAD_VERSION,
        "generated_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "pools": dict(sorted(pools.items())),
        "running": dict(sorted(running.items())),
        "settings": dict(settings or {}),
    }


def touches_doomed_job_inputs(paths: Iterable[str]) -> bool:
    for path in paths:
        if path in DOOMED_INPUT_FILES or path.startswith(DOOMED_INPUT_PREFIXES):
            return True
        if any(marker in path for marker in DOOMED_INPUT_MARKERS):
            return True
    return False


def pr_changed_paths(pr: Mapping[str, Any]) -> list[str] | None:
    """Changed paths, or None when the diff cannot be read in full."""
    files = pr.get("files") or {}
    if (files.get("pageInfo") or {}).get("hasNextPage"):
        return None
    nodes = files.get("nodes")
    if nodes is None:
        return None
    return [str(node.get("path")) for node in nodes]


def run_head_owner(run: Mapping[str, Any]) -> str:
    repo = run.get("head_repository") or {}
    owner = repo.get("owner") or {}
    return str(owner.get("login") or "").lower()


def resolve_pull_request(run: Mapping[str, Any], candidates: Sequence[Mapping[str, Any]]) -> Mapping[str, Any] | None:
    """Pick the pull request a pull_request-event run belongs to, or None if unsure."""
    owner = run_head_owner(run)
    prs = [pr for pr in candidates if str(((pr.get("headRepositoryOwner") or {}).get("login")) or "").lower() == owner]
    if not prs:
        return None
    numbers = {pr.get("number") for pr in run.get("pull_requests") or ()}
    by_number = [pr for pr in prs if pr.get("number") in numbers]
    if len(by_number) == 1:
        return by_number[0]
    same_head = [pr for pr in prs if pr.get("headRefOid") == run.get("head_sha")]
    open_same_head = [pr for pr in same_head if pr.get("state") == "OPEN"]
    if len(open_same_head) == 1:
        return open_same_head[0]
    if len(same_head) == 1:
        return same_head[0]
    open_prs = [pr for pr in prs if pr.get("state") == "OPEN"]
    if len(open_prs) == 1:
        return open_prs[0]
    if not open_prs and len(prs) == 1:
        return prs[0]
    return None


def had_label_at(pr: Mapping[str, Any], label: str, when: dt.datetime) -> bool | None:
    """Whether `label` was on the PR at `when`, from its label timeline.

    None means the timeline cannot say (no event for that label at all while
    the label is absent now is taken as "never had it"; a label present now
    with no events is unknowable).
    """
    events = []
    for node in ((pr.get("timelineItems") or {}).get("nodes") or ()):
        name = ((node.get("label") or {}).get("name"))
        created = parse_time(node.get("createdAt"))
        if name != label or created is None:
            continue
        events.append((created, node.get("__typename")))
    events.sort()
    before = [kind for created, kind in events if created <= when]
    if before:
        return before[-1] == "LabeledEvent"
    if events:
        # Every event is later: the label state before them is the opposite of
        # the first one.
        return events[0][1] == "UnlabeledEvent"
    has_now = label in {n.get("name") for n in ((pr.get("labels") or {}).get("nodes") or ())}
    return None if has_now else False


def pr_labels(pr: Mapping[str, Any]) -> set[str]:
    return {str(n.get("name")) for n in ((pr.get("labels") or {}).get("nodes") or ())}


def labels_complete(pr: Mapping[str, Any]) -> bool:
    return not ((pr.get("labels") or {}).get("pageInfo") or {}).get("hasNextPage")


@dataclasses.dataclass(frozen=True)
class Candidate:
    run: Mapping[str, Any]
    category: str
    reason: str
    usage: MacosUsage
    pr: Mapping[str, Any] | None = None


def classify(
    run: Mapping[str, Any],
    usage: MacosUsage,
    pr: Mapping[str, Any] | None,
    *,
    newer_ci_run_waiting: bool,
    pull_request_policy: str,
    now: dt.datetime,
) -> tuple[str, str] | None:
    """Return (category, reason) for a wasteful run, or None to leave it alone."""
    if usage.held == 0 or protected_reason(run):
        return None
    event = run.get("event")
    branch = run.get("head_branch") or ""

    if event == "push":
        if branch.startswith(EXPERIMENT_BRANCH_PREFIXES):
            return "experiment", f"push-triggered experiment on {branch}"
        return None

    if event != "pull_request" or pr is None:
        return None

    number = pr.get("number")
    state = pr.get("state")
    if state == "MERGED":
        return "stale-pr", f"PR #{number} is merged"
    if state == "CLOSED":
        return "stale-pr", f"PR #{number} is closed"
    if state != "OPEN":
        return None
    if pr.get("headRefOid") and pr.get("headRefOid") != run.get("head_sha"):
        return "stale-pr", f"superseded: PR #{number} head is now {str(pr.get('headRefOid'))[:9]}"

    if (
        run.get("path") == CI_WORKFLOW_PATH
        and pull_request_policy.strip() == COMPILE_ONLY_POLICY
        and FULL_SUITE_LABEL not in pr_labels(pr)
        and newer_ci_run_waiting
        and not usage.compile_admission_running
    ):
        created = parse_time(run.get("created_at"))
        if created and had_label_at(pr, FULL_SUITE_LABEL, created) is True:
            return "label-dropped", f"full suite, but PR #{number} no longer has `{FULL_SUITE_LABEL}`"

    # Doomed: ci-status is already decided against this run. Reaching here means
    # the PR is open and this run is still its current head, so unlike the
    # categories above the run is live and its remaining jobs are readable
    # output. Everything unknown therefore preserves the run.
    if (
        run.get("path") == CI_WORKFLOW_PATH
        and usage.decided_by
        and usage.decided_at is not None
        # A re-run replays a subset of jobs, so an older attempt's failure is
        # not evidence about this one.
        and run.get("run_attempt") == 1
        and now - usage.decided_at >= DOOMED_GRACE
        and JANITOR_OPT_OUT_LABEL not in pr_labels(pr)
    ):
        changed = pr_changed_paths(pr)
        # An unreadable diff is not evidence that this run is not the fix.
        if changed is not None and not touches_doomed_job_inputs(changed):
            return "doomed", (
                f"ci-status already decided for PR #{number} ({branch}): `{usage.decided_by}` "
                f"failed {format_age(now - usage.decided_at)} ago, "
                f"{usage.held} macOS job(s) still held"
            )
    return None


def newer_ci_run_waiting(run: Mapping[str, Any], runs: Iterable[Mapping[str, Any]]) -> bool:
    """A later CI run for the same PR branch is in flight to take over ci-status."""
    if run.get("path") != CI_WORKFLOW_PATH:
        return False
    created = parse_time(run.get("created_at"))
    for other in runs:
        if other.get("id") == run.get("id") or other.get("path") != CI_WORKFLOW_PATH:
            continue
        if other.get("event") != "pull_request" or other.get("head_branch") != run.get("head_branch"):
            continue
        if run_head_owner(other) != run_head_owner(run):
            continue
        other_created = parse_time(other.get("created_at"))
        if created and other_created and other_created > created and other.get("status") in IN_FLIGHT_RUN_STATUSES:
            return True
    return False


@dataclasses.dataclass
class Decision:
    candidate: Candidate
    action: str  # "cancel" or "skip"
    note: str = ""


@dataclasses.dataclass
class Plan:
    queued_macos_jobs: int
    running_macos_jobs: int
    threshold: int
    decisions: list[Decision]
    queued_by_pool: Mapping[str, int] = dataclasses.field(default_factory=dict)

    @property
    def over_threshold(self) -> bool:
        return any(count > self.threshold for count in self.queued_by_pool.values())

    def to_cancel(self) -> list[Candidate]:
        return [d.candidate for d in self.decisions if d.action == "cancel"]


def pr_key(run: Mapping[str, Any]) -> tuple[str, str]:
    return (run_head_owner(run), str(run.get("head_branch") or ""))


def build_plan(
    runs: Sequence[Mapping[str, Any]],
    jobs_by_run: Mapping[int, Sequence[Mapping[str, Any]]],
    prs_by_branch: Mapping[str, Sequence[Mapping[str, Any]]],
    *,
    threshold: int,
    max_cancels: int,
    pull_request_policy: str,
    now: dt.datetime,
) -> Plan:
    usages = {run["id"]: macos_usage(jobs_by_run.get(run["id"], ())) for run in runs}
    queued = sum(u.queued for u in usages.values())
    running = sum(u.running for u in usages.values())
    queued_by_pool: dict[str, int] = {}
    for usage in usages.values():
        for pool, count in usage.queued_by_pool.items():
            queued_by_pool[pool] = queued_by_pool.get(pool, 0) + count

    candidates: list[Candidate] = []
    for run in runs:
        usage = usages[run["id"]]
        pr = None
        if run.get("event") == "pull_request":
            pr = resolve_pull_request(run, prs_by_branch.get(str(run.get("head_branch") or ""), ()))
        verdict = classify(
            run, usage, pr,
            newer_ci_run_waiting=newer_ci_run_waiting(run, runs),
            pull_request_policy=pull_request_policy,
            now=now,
        )
        if verdict:
            candidates.append(Candidate(run, verdict[0], verdict[1], usage, pr))

    initially_backed_up = {pool for pool, count in queued_by_pool.items() if count > threshold}

    def order(candidate: Candidate) -> tuple[int, int, str, int]:
        # Runs holding a backed-up pool take the shared cap first; a stale run on
        # an idle pool frees nothing anyone is waiting for.
        idle = not initially_backed_up.intersection(candidate.usage.held_by_pool)
        return (int(idle), CATEGORY_ORDER.index(candidate.category),
                str(candidate.run.get("created_at") or ""), candidate.run["id"])

    def needs_pressure(candidate: Candidate) -> bool:
        # A re-run or a no-janitor label means someone wants this output.
        return candidate.category != "stale-pr" or deliberate(candidate)

    def deliberate(candidate: Candidate) -> bool:
        pr = candidate.pr or {}
        # An unread label page may hold no-janitor, so treat it as present.
        return ((candidate.run.get("run_attempt") or 1) > 1 or JANITOR_OPT_OUT_LABEL in pr_labels(pr)
                or not labels_complete(pr))

    candidates.sort(key=order)
    decisions: list[Decision] = []
    projected = dict(queued_by_pool)
    cancels = 0
    for candidate in candidates:
        backed_up = {pool for pool, count in projected.items() if count > threshold}
        # Nobody reads a merged, closed or superseded PR's results, so that run
        # is waste on any pool; every other category waits for a backed-up one.
        if needs_pressure(candidate):
            if not backed_up:
                busiest = max(projected.values(), default=0)
                decisions.append(Decision(
                    candidate, "skip", f"busiest pool projected at {busiest} queued, not over {threshold}"))
                continue
            if not backed_up.intersection(candidate.usage.held_by_pool):
                decisions.append(Decision(candidate, "skip", "its macOS jobs are on pools that are not backed up"))
                continue
        if cancels >= max_cancels:
            decisions.append(Decision(candidate, "skip", f"per-sweep cap of {max_cancels} reached"))
            continue
        decisions.append(Decision(candidate, "cancel"))
        cancels += 1
        # Each cancelled queued job leaves its pool's queue; each cancelled
        # running job frees a slot that the pool's next queued job takes.
        for pool, held in candidate.usage.held_by_pool.items():
            if pool in projected:
                projected[pool] = max(0, projected[pool] - held)
    return Plan(queued, running, threshold, decisions, queued_by_pool)


def branches_to_resolve(
    runs: Iterable[Mapping[str, Any]],
    jobs_by_run: Mapping[int, Sequence[Mapping[str, Any]]],
) -> list[str]:
    """PR branches worth one GraphQL lookup: PR runs that hold macOS jobs."""
    branches = set()
    for run in runs:
        if run.get("event") != "pull_request" or protected_reason(run):
            continue
        if macos_usage(jobs_by_run.get(run["id"], ())).held and run.get("head_branch"):
            branches.add(str(run["head_branch"]))
    return sorted(branches)


PR_FIELDS = """
        number state headRefOid url
        headRepositoryOwner { login }
        labels(first: 100) { pageInfo { hasNextPage } nodes { name } }
        files(first: 100) { pageInfo { hasNextPage } nodes { path } }
        timelineItems(last: 50, itemTypes: [LABELED_EVENT, UNLABELED_EVENT]) {
          nodes {
            __typename
            ... on LabeledEvent { createdAt label { name } }
            ... on UnlabeledEvent { createdAt label { name } }
          }
        }
"""


def graphql_query(owner: str, name: str, branches: Sequence[str]) -> tuple[str, dict[str, Any]]:
    """One query that resolves every branch to its recent pull requests."""
    variables: dict[str, Any] = {"owner": owner, "name": name}
    params = ["$owner: String!", "$name: String!"]
    fields = []
    for index, branch in enumerate(branches):
        variables[f"b{index}"] = branch
        params.append(f"$b{index}: String!")
        fields.append(
            f"    b{index}: pullRequests(headRefName: $b{index}, first: 5, "
            f"orderBy: {{field: CREATED_AT, direction: DESC}}) {{\n      nodes {{{PR_FIELDS}      }}\n    }}"
        )
    query = (
        f"query({', '.join(params)}) {{\n  repository(owner: $owner, name: $name) {{\n"
        + "\n".join(fields)
        + "\n  }\n}"
    )
    return query, variables


def parse_graphql_prs(response: Mapping[str, Any], branches: Sequence[str]) -> dict[str, list[dict[str, Any]]]:
    repository = ((response.get("data") or {}).get("repository")) or {}
    result: dict[str, list[dict[str, Any]]] = {}
    for index, branch in enumerate(branches):
        connection = repository.get(f"b{index}") or {}
        result[branch] = list(connection.get("nodes") or [])
    return result


def render_summary(plan: Plan, *, dry_run: bool, now: dt.datetime, results: Mapping[int, str] | None = None) -> str:
    results = results or {}
    mode = "dry run" if dry_run else "live"
    lines = [
        f"## CI queue janitor ({mode})",
        "",
        f"Queued macOS jobs: **{plan.queued_macos_jobs}** (threshold {plan.threshold} per pool); "
        f"running macOS jobs: {plan.running_macos_jobs}.",
        "",
    ]
    if plan.queued_by_pool:
        lines.append("Queued by pool: " + ", ".join(
            f"`{pool}` {count}" for pool, count in sorted(plan.queued_by_pool.items(), key=lambda item: -item[1])) + ".")
        lines.append("")
    if not plan.decisions:
        lines.append("No wasteful macOS demand found.")
        return "\n".join(lines) + "\n"
    if not plan.over_threshold:
        if plan.to_cancel():
            verb = "would be cancelled" if dry_run else "are cancelled"
            lines.append("No pool is over the threshold, so only runs for merged, closed or superseded "
                         f"pull requests {verb}. Candidates seen:")
        else:
            lines.append("No pool is over the threshold, so nothing is cancelled. Candidates seen:")
        lines.append("")
    lines.append("| Decision | Run | Workflow | Reason | Queued age | macOS jobs (queued/running) |")
    lines.append("| --- | --- | --- | --- | --- | --- |")
    for decision in plan.decisions:
        run = decision.candidate.run
        usage = decision.candidate.usage
        if decision.action == "cancel":
            verb = results.get(run["id"]) or ("would cancel" if dry_run else "cancel")
        else:
            verb = f"keep ({decision.note})"
        age = format_age(now - usage.oldest_queued_at) if usage.oldest_queued_at else "-"
        url = run.get("html_url") or f"run {run.get('id')}"
        name = str(run.get("name") or run.get("path") or "").replace("|", "\\|")
        reason = f"({decision.candidate.category}) {decision.candidate.reason}".replace("|", "\\|")
        lines.append(f"| {verb} | {url} | {name} | {reason} | {age} | {usage.queued}/{usage.running} |")
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# Orphaned runs
# ---------------------------------------------------------------------------
#
# GitHub (or Blacksmith behind it) sometimes loses a job's runner assignment:
# the job stays `queued` with no runner_name while its pool is idle, and the
# run never finishes. It burns nothing, but it can hold a concurrency group
# (ios-appstore-upload.yml's `ios-app-store-production`), and a stuck
# required job such as `ci-status` blocks its pull request forever. This is a
# separate category from the backlog policy above: it is not gated on a pool
# being backed up, has its own small cap, and reads only the runs and jobs the
# sweep already fetched.


def job_pool_key(job: Mapping[str, Any]) -> str:
    """Every label a job asked for: runners that can take it serve all of them."""
    return ",".join(sorted({str(label).lower() for label in job.get("labels") or ()}))


def never_assigned(job: Mapping[str, Any]) -> bool:
    # `waiting` (environment approval) and `pending` (concurrency) are
    # deliberate holds, not lost assignments.
    return job.get("status") == "queued" and not job.get("runner_name")


@dataclasses.dataclass(frozen=True)
class Orphan:
    run: Mapping[str, Any]
    evidence: str
    # None for a run that is itself stuck in `queued` without usable jobs.
    job_name: str | None = None
    queued_since: dt.datetime | None = None
    # Other jobs of the run still executing; the run waits for them.
    running_jobs: int = 0


def served_times(jobs_by_run: Mapping[int, Sequence[Mapping[str, Any]]]) -> dict[str, list[dt.datetime]]:
    """Per label set, when each job that got a runner was created: a lost assignment's evidence."""
    served: dict[str, list[dt.datetime]] = {}
    for jobs in jobs_by_run.values():
        for job in jobs:
            created = parse_time(job.get("created_at"))
            if job.get("runner_name") and created is not None:
                served.setdefault(job_pool_key(job), []).append(created)
    return served


def stuck_by_pool(read: Mapping[int, Sequence[Mapping[str, Any]]], jobs_by_run: Mapping[int, Sequence[Mapping[str, Any]]],
                  *, min_age: dt.timedelta, now: dt.datetime) -> dict[str, tuple[int, int, dt.timedelta]]:
    """Per label set, over READ's jobs queued with no runner past MIN_AGE: (how many, how many a newer served job in
    JOBS_BY_RUN proves lost, the oldest's age). A dry run shows why a stuck tail is or is not cancelled."""
    served = served_times(jobs_by_run)
    found: dict[str, tuple[int, int, dt.timedelta]] = {}
    for jobs in read.values():
        for job in jobs:
            queued_at = parse_time(job.get("created_at"))
            if not never_assigned(job) or queued_at is None or now - queued_at < min_age:
                continue
            pool = job_pool_key(job)
            count, proven, oldest = found.get(pool, (0, 0, dt.timedelta(0)))
            lost = any(created > queued_at for created in served.get(pool, ()))
            found[pool] = (count + 1, proven + lost, max(oldest, now - queued_at))
    return found


def find_orphans(
    runs: Sequence[Mapping[str, Any]],
    jobs_by_run: Mapping[int, Sequence[Mapping[str, Any]]],
    *,
    min_age: dt.timedelta,
    now: dt.datetime,
) -> list[Orphan]:
    """In-flight runs holding a job the runner scheduler lost.

    A job is orphaned when it has been `queued` with no runner for `min_age`
    and a job on exactly the same labels that was created after it has
    already been given a runner. A backed-up pool serves its queue roughly
    in order, so a newer job overtaking this one means the pool had capacity
    and skipped it; a merely backed-up pool leaves every newer job queued too
    and is never read as orphaned. Without that evidence (a pool that served
    nothing, or none of whose newer jobs are in this sweep's inventory), a
    job is only orphaned after GHOST_QUEUED_RUN_AGE, as is a run still in
    `queued` that long, whose jobs the sweep never lists (needs_jobs).
    """
    hard_age = max(GHOST_QUEUED_RUN_AGE, min_age)
    served = served_times(jobs_by_run)

    orphans: list[Orphan] = []
    for run in runs:
        if run.get("status") not in IN_FLIGHT_RUN_STATUSES:
            continue
        jobs = jobs_by_run.get(run["id"]) or ()
        running = sum(1 for job in jobs if job.get("status") in RUNNING_JOB_STATUSES)
        found: Orphan | None = None
        for job in jobs:
            if not never_assigned(job):
                continue
            queued_at = parse_time(job.get("created_at"))
            if queued_at is None or now - queued_at < min_age:
                continue
            pool = job_pool_key(job)
            age = format_age(now - queued_at)
            newer = sum(1 for created in served.get(pool, ()) if created > queued_at)
            if newer:
                evidence = (f"`{job.get('name')}` queued {age} with no runner while {newer} newer job(s) "
                            f"on `{pool}` got one")
            elif now - queued_at >= hard_age:
                evidence = f"`{job.get('name')}` queued {age} with no runner on `{pool}`"
            else:
                continue
            if found is None or (found.queued_since is not None and queued_at < found.queued_since):
                found = Orphan(run, evidence, str(job.get("name") or ""), queued_at, running)
        if found is not None:
            orphans.append(found)
            continue
        created = parse_time(run.get("created_at"))
        if run.get("status") == "queued" and created is not None and now - created >= hard_age and not running:
            orphans.append(Orphan(run, f"run still queued after {format_age(now - created)}", None, created, 0))
    return orphans


def orphan_protected_reason(run: Mapping[str, Any]) -> str | None:
    """Why an orphaned run is reported but left for a human.

    An orphaned job does not prove that its delivery run never started:
    completed builds and needs-blocked jobs may surround the queued job.
    Delivery runs therefore keep the same protection as backlog cleanup.
    Other main schedules and TestFlight uploads remain eligible.
    """
    if is_delivery_run(run):
        return "nightly/DEV/promote delivery workflow"
    event = run.get("event") or ""
    branch = run.get("head_branch") or ""
    if event in ORPHAN_PROTECTED_EVENTS:
        return f"{event} event"
    if TAG_LIKE_REF.match(branch):
        return f"tag-like ref {branch}"
    if ORPHAN_PROTECTED_WORKFLOW.search(" ".join(str(run.get(key) or "") for key in ("name", "path"))):
        return "release/publish workflow"
    return None


PULL_REQUEST_EVENTS = ("pull_request", "pull_request_target")


def left_to_github(orphan: Orphan, now: dt.datetime) -> bool:
    """A ghost past GHOST_GIVE_UP_AGE that no human was asked to look at."""
    return (orphan.job_name is None and orphan.queued_since is not None
            and now - orphan.queued_since >= GHOST_GIVE_UP_AGE and orphan_protected_reason(orphan.run) is None)


def orphan_branches(orphans: Iterable[Orphan], now: dt.datetime) -> list[str]:
    """PR branches whose `no-janitor` label the orphan plan needs."""
    return sorted({str(o.run["head_branch"]) for o in orphans
                   if o.run.get("event") in PULL_REQUEST_EVENTS and o.run.get("head_branch")
                   and not left_to_github(o, now)})


@dataclasses.dataclass
class OrphanDecision:
    orphan: Orphan
    action: str  # "cancel", "skip" or "github-side" (past GHOST_GIVE_UP_AGE)
    note: str = ""


def linux_cancel_cap(cap: int, limits: Mapping[str, Mapping[str, int]]) -> int:
    """CAP, lowered so this sweep's Linux cancels leave LINUX_CANCEL_BUDGET_FLOOR of the core budget; CAP when no
    budget header was seen."""
    remaining = (limits.get("core") or {}).get("remaining")
    if remaining is None:
        return cap
    return max(0, min(cap, (remaining - LINUX_CANCEL_BUDGET_FLOOR) // ORPHAN_CANCEL_CALLS))


def build_orphan_plan(
    orphans: Sequence[Orphan],
    prs_by_branch: Mapping[str, Sequence[Mapping[str, Any]]],
    *,
    max_cancels: int,
    exclude_ids: set[int],
    now: dt.datetime,
) -> list[OrphanDecision]:
    """Which orphans to cancel this sweep, under their own cap.

    Lost assignments go first, oldest first: they are the ones holding a
    pull request's required check or a concurrency group today. Runs stuck in
    `queued` for days follow, in an order that rotates every sweep, so a run
    GitHub refuses to cancel cannot hold the cap forever. Past
    GHOST_GIVE_UP_AGE a ghost is left to GitHub and never tried again,
    unless it is protected: that row stays for the human it names.
    """
    lost = sorted((o for o in orphans if o.job_name is not None and o.run["id"] not in exclude_ids),
                  key=lambda o: (o.queued_since or now, o.run["id"]))
    ghosts = sorted((o for o in orphans if o.job_name is None and o.run["id"] not in exclude_ids),
                    key=lambda o: o.run["id"])
    decisions: list[OrphanDecision] = []
    retry: list[Orphan] = []
    for ghost in ghosts:
        if left_to_github(ghost, now):
            decisions.append(OrphanDecision(ghost, "github-side"))
        else:
            retry.append(ghost)
    ghosts = retry
    if ghosts:
        offset = int(now.timestamp() // 600) % len(ghosts)
        ghosts = ghosts[offset:] + ghosts[:offset]

    cancels = 0
    for orphan in lost + ghosts:
        run = orphan.run
        protected = orphan_protected_reason(run)
        if protected:
            decisions.append(OrphanDecision(orphan, "skip", f"{protected}; left for a human"))
            continue
        if orphan.running_jobs:
            # Siblings still running are output someone may read, and
            # force-cancel would skip their cleanup. The run is still an
            # orphan once they finish.
            decisions.append(OrphanDecision(orphan, "skip", f"{orphan.running_jobs} other job(s) still running"))
            continue
        if run.get("event") in PULL_REQUEST_EVENTS:
            pr = resolve_pull_request(run, prs_by_branch.get(str(run.get("head_branch") or ""), ()))
            if pr is not None and JANITOR_OPT_OUT_LABEL in pr_labels(pr):
                decisions.append(OrphanDecision(orphan, "skip", f"PR #{pr.get('number')} is labelled "
                                                f"`{JANITOR_OPT_OUT_LABEL}`"))
                continue
        if cancels >= max_cancels:
            decisions.append(OrphanDecision(orphan, "skip", f"orphan cap of {max_cancels} reached"))
            continue
        decisions.append(OrphanDecision(orphan, "cancel"))
        cancels += 1
    return decisions


def parked_pull_request_runs(
    runs: Sequence[Mapping[str, Any]],
    *,
    now: dt.datetime,
    min_age: dt.timedelta = HOLDER_PENDING_AGE,
) -> list[Mapping[str, Any]]:
    """Pull request runs `pending` behind their concurrency group for min_age, oldest first."""
    parked = []
    for run in runs:
        created = parse_time(run.get("created_at"))
        if (run.get("status") == "pending" and run.get("event") in PULL_REQUEST_EVENTS and run.get("head_branch")
                and run.get("workflow_id") and created is not None and now - created >= min_age):
            parked.append(run)
    return sorted(parked, key=lambda run: (str(run.get("created_at") or ""), run["id"]))


def holder_candidates(parked: Mapping[str, Any], branch_runs: Iterable[Mapping[str, Any]]) -> list[Mapping[str, Any]]:
    """Older in-flight runs of parked's workflow and branch at another head, oldest first."""
    parked_at = parse_time(parked.get("created_at"))
    found = []
    for run in branch_runs:
        created = parse_time(run.get("created_at"))
        if (run.get("id") != parked.get("id") and run.get("status") in ("queued", "in_progress")
                and run.get("event") in PULL_REQUEST_EVENTS
                and run.get("workflow_id") == parked.get("workflow_id")
                and run.get("head_branch") == parked.get("head_branch")
                and run.get("head_sha") != parked.get("head_sha")
                and created is not None and parked_at is not None and created < parked_at):
            found.append(run)
    return sorted(found, key=lambda run: (str(run.get("created_at") or ""), run["id"]))


def concurrency_holder(
    parked: Mapping[str, Any],
    candidates: Sequence[Mapping[str, Any]],
    jobs_by_run: Mapping[int, Sequence[Mapping[str, Any]]],
    *,
    now: dt.datetime,
    min_wait: dt.timedelta = HOLDER_JOB_WAIT,
) -> Orphan | None:
    """The superseded run holding parked's group with nothing that can run, as an Orphan, or None.

    A holder is never running anything: every unfinished job is `queued` with no runner for min_wait (a job in
    `waiting` is an environment approval and keeps the run). Its output is for a head the pull request has moved
    past, which category (b) already treats as waste on any pool.
    """
    parked_at = parse_time(parked.get("created_at"))
    for holder in candidates:
        jobs = jobs_by_run.get(holder["id"])
        if jobs is None:
            continue
        unfinished = [job for job in jobs if job.get("status") != "completed"]
        if any(not never_assigned(job) for job in unfinished):
            continue
        times = [parse_time(job.get("created_at")) for job in unfinished]
        if any(when is None or now - when < min_wait for when in times):
            continue
        holder_at = parse_time(holder.get("created_at")) or now
        if not unfinished and now - holder_at < min_wait:
            continue
        since = min(when for when in times if when is not None) if times else holder_at
        parked_for = format_age(now - parked_at) if parked_at else "-"
        head = str(holder.get("head_sha") or "")[:9]
        lead = (f"superseded at {head}, holds the concurrency group of pending run {parked['id']} "
                f"(head {str(parked.get('head_sha') or '')[:9]}, parked {parked_for})")
        if unfinished:
            names = ", ".join(f"`{job.get('name')}`" for job in unfinished[:3])
            evidence = (f"{lead}; its only unfinished job(s) {names} queued {format_age(now - since)} "
                        f"with no runner on `{job_pool_key(unfinished[0])}`")
        else:
            evidence = f"{lead}; every job finished but the run still reads {holder.get('status')}"
        return Orphan(holder, evidence, str(unfinished[0].get("name") or "") if unfinished else "", since, 0)
    return None


def find_concurrency_holders(
    github: "GitHub",
    runs: Sequence[Mapping[str, Any]],
    *,
    now: dt.datetime,
    limit: int = MAX_HOLDER_LOOKUPS,
) -> tuple[list[Orphan], list[str]]:
    """Look up the holder of each parked pull request run, oldest parked first, up to `limit` lookups.

    The in-flight listing reads MAX_RUN_PAGES pages per status, newest first, so during a backlog the holder (the
    oldest queued run) is often not in it: each lookup lists the parked run's own workflow and branch instead. A
    failed read skips that run and is reported; it never fails the sweep.
    """
    holders: list[Orphan] = []
    errors: list[str] = []
    seen: set[int] = set()
    for parked in parked_pull_request_runs(runs, now=now)[:limit]:
        try:
            candidates = [run for run in holder_candidates(
                parked, github.branch_runs(int(parked["workflow_id"]), str(parked["head_branch"])))
                if run["id"] not in seen]
            jobs = {run["id"]: github.jobs(run["id"]) for run in candidates[:1]}
        except RuntimeError as error:
            errors.append(f"run {parked['id']}: {error}")
            continue
        holder = concurrency_holder(parked, candidates[:1], jobs, now=now)
        if holder is not None:
            seen.add(holder.run["id"])
            holders.append(holder)
    return holders, errors


def render_holder_summary(
    decisions: Sequence[OrphanDecision],
    parked: Sequence[Mapping[str, Any]],
    *,
    dry_run: bool,
    now: dt.datetime,
    errors: Sequence[str] = (),
    results: Mapping[int, str] | None = None,
) -> str:
    results = results or {}
    lines = [
        "",
        "### Concurrency holders",
        "",
        f"Pull request runs `pending` {format_age(HOLDER_PENDING_AGE)} behind their concurrency group, held by an "
        f"older run at a superseded head whose only unfinished jobs queued {format_age(HOLDER_JOB_WAIT)} with no "
        "runner. A plain cancel does not end such a run, so it is force-cancelled.",
        "",
    ]
    late = [run for run in parked if (parse_time(run.get("created_at")) or now) <= now - PARKED_ALERT_AGE]
    if late:
        oldest = late[0]
        lines.append(f"{len(late)} pull request run(s) parked over {format_age(PARKED_ALERT_AGE)}; oldest "
                     f"{format_age(now - (parse_time(oldest.get('created_at')) or now))}: "
                     f"{oldest.get('html_url') or oldest.get('id')}.")
        lines.append("")
    for error in errors:
        lines.append(f"- lookup failed: {error}")
    if not decisions:
        lines.append("No concurrency holders found.")
        return "\n".join(lines) + "\n"
    lines.append("| Decision | Run | Workflow | Evidence |")
    lines.append("| --- | --- | --- | --- |")
    for decision in decisions:
        run = decision.orphan.run
        if decision.action == "cancel":
            verb = results.get(run["id"]) or ("would force-cancel" if dry_run else "cancel")
        else:
            verb = f"keep ({decision.note})"
        name = str(run.get("name") or run.get("path") or "").replace("|", "\\|")
        evidence = decision.orphan.evidence.replace("|", "\\|")
        lines.append(f"| {verb.replace('|', '/')} | {run.get('html_url') or run.get('id')} | {name} | {evidence} |")
    return "\n".join(lines) + "\n"


def parked_alert(parked: Sequence[Mapping[str, Any]], *, now: dt.datetime) -> str | None:
    """One ::error:: workflow command when any pull request run is parked over PARKED_ALERT_AGE."""
    late = [run for run in parked if (parse_time(run.get("created_at")) or now) <= now - PARKED_ALERT_AGE]
    if not late:
        return None
    oldest = late[0]
    age = format_age(now - (parse_time(oldest.get("created_at")) or now))
    return (f"::error title=Runs parked behind a concurrency group::{len(late)} pull request run(s) pending over "
            f"{format_age(PARKED_ALERT_AGE)} with no jobs; oldest {age} ({oldest.get('name')}, "
            f"{oldest.get('html_url') or oldest.get('id')})")


def _cancel_refused(error: RuntimeError) -> bool:
    """Whether GitHub rejected a cancellation because the run cannot be cancelled."""
    return "(409)" in str(error)


def _force_cancel(github: "GitHub", orphan: Orphan, why: str) -> str:
    try:
        github.force_cancel(orphan.run["id"])
    except RuntimeError as error:
        return f"stuck: GitHub refused cancel and force-cancel ({why}; {error})"
    return f"force-cancelled ({why})"


def cancel_plan(
    github: "GitHub",
    candidates: Sequence[Candidate],
) -> tuple[dict[int, str], int]:
    """Cancel planned runs, treating GitHub's uncancellable-run race as benign."""
    results: dict[int, str] = {}
    failures = 0
    for candidate in candidates:
        run_id = candidate.run["id"]
        try:
            # The inventory is seconds old; drop anything that finished or
            # moved to a new head in between.
            current = github.run(run_id)
            if current.get("status") not in IN_FLIGHT_RUN_STATUSES:
                results[run_id] = f"skipped (now {current.get('status')})"
                continue
            if current.get("head_sha") != candidate.run.get("head_sha"):
                results[run_id] = "skipped (head changed)"
                continue
        except RuntimeError as error:
            failures += 1
            results[run_id] = f"failed: {error}"
            continue
        try:
            github.cancel(run_id)
            results[run_id] = "cancelled"
        except RuntimeError as error:
            if not _cancel_refused(error):
                failures += 1
                results[run_id] = f"failed: {error}"
                continue
            try:
                github.force_cancel(run_id)
            except RuntimeError as force_error:
                if not _cancel_refused(force_error):
                    failures += 1
                    results[run_id] = f"failed: {force_error}"
                else:
                    results[run_id] = (f"stuck: GitHub refused cancel and force-cancel "
                                       f"(cancel refused: {error}; {force_error})")
            else:
                results[run_id] = f"force-cancelled (cancel refused: {error})"
    return results, failures


def cancel_orphans(
    github: "GitHub",
    decisions: Sequence[OrphanDecision],
    *,
    sleep: Any = None,
    recheck_seconds: float = ORPHAN_RECHECK_SECONDS,
) -> tuple[dict[int, str], int]:
    """Cancel, then force-cancel what a normal cancel leaves in flight.

    GitHub documents force-cancel for runs that do not respond to cancel,
    which is how orphaned runs often behave. A run GitHub will not end either
    way (ios-testflight.yml has met these) is reported, not counted as a
    failure: nothing the next sweep does differently would change that.
    """
    results: dict[int, str] = {}
    failures = 0
    pending: list[Orphan] = []
    for decision in decisions:
        if decision.action != "cancel":
            continue
        orphan = decision.orphan
        run_id = orphan.run["id"]
        try:
            current = github.run(run_id)
            if current.get("status") not in IN_FLIGHT_RUN_STATUSES:
                results[run_id] = f"skipped (now {current.get('status')})"
                continue
        except RuntimeError as error:
            failures += 1
            results[run_id] = f"failed: {error}"
            continue
        try:
            github.cancel(run_id)
        except RuntimeError as error:
            results[run_id] = _force_cancel(github, orphan, f"cancel refused: {error}")
            continue
        pending.append(orphan)
    if pending:
        (sleep or time.sleep)(recheck_seconds)
    for orphan in pending:
        run_id = orphan.run["id"]
        try:
            status = github.run(run_id).get("status")
        except RuntimeError as error:
            failures += 1
            results[run_id] = f"failed: {error}"
            continue
        if status not in IN_FLIGHT_RUN_STATUSES:
            results[run_id] = "cancelled"
        else:
            results[run_id] = _force_cancel(github, orphan, f"cancel left it {status}")
    return results, failures


def render_orphan_summary(
    decisions: Sequence[OrphanDecision],
    *,
    dry_run: bool,
    now: dt.datetime,
    min_age: dt.timedelta,
    results: Mapping[int, str] | None = None,
) -> str:
    results = results or {}
    lines = [
        "",
        "### Orphaned runs",
        "",
        f"A job queued with no runner for {format_age(min_age)} while a newer job on its pool got one, or "
        f"anything still queued after {format_age(max(GHOST_QUEUED_RUN_AGE, min_age))}. Cancelled whatever the "
        "queue length, under their own cap.",
        "",
    ]
    if not decisions:
        lines.append("No orphaned runs found.")
        return "\n".join(lines) + "\n"
    given_up = [d for d in decisions if d.action == "github-side"]
    decisions = [d for d in decisions if d.action != "github-side"]
    if given_up:
        oldest = min(d.orphan.queued_since for d in given_up if d.orphan.queued_since)
        lines.append(f"{len(given_up)} run(s) still queued after {format_age(GHOST_GIVE_UP_AGE)} are left to "
                     f"GitHub, which refuses to cancel them; oldest queued {format_age(now - oldest)}.")
        lines.append("")
    if not decisions:
        return "\n".join(lines) + "\n"
    lines.append("| Decision | Run | Workflow | Evidence | Queued age |")
    lines.append("| --- | --- | --- | --- | --- |")
    for decision in decisions:
        run = decision.orphan.run
        if decision.action == "cancel":
            verb = results.get(run["id"]) or ("would cancel" if dry_run else "cancel")
        else:
            verb = f"keep ({decision.note})"
        since = decision.orphan.queued_since
        age = format_age(now - since) if since else "-"
        url = run.get("html_url") or f"run {run.get('id')}"
        name = str(run.get("name") or run.get("path") or "").replace("|", "\\|")
        evidence = decision.orphan.evidence.replace("|", "\\|")
        lines.append(f"| {verb.replace('|', '/')} | {url} | {name} | {evidence} | {age} |")
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# GitHub I/O
# ---------------------------------------------------------------------------


RATE_LIMIT_HEADERS = {
    "limit": "X-RateLimit-Limit",
    "remaining": "X-RateLimit-Remaining",
    "used": "X-RateLimit-Used",
    "reset": "X-RateLimit-Reset",
}


def read_rate_limit(headers: Any) -> tuple[str, dict[str, int]] | None:
    """(resource, {limit, remaining, used, reset}) from a response's rate limit headers, or None.

    Every workflow in the repository spends the same GITHUB_TOKEN
    installation budget. On 2026-10-06 that budget ran out, and the required
    CLA and migration checks failed on every pull request.
    """
    if headers is None:
        return None
    values: dict[str, int] = {}
    for key, name in RATE_LIMIT_HEADERS.items():
        raw = headers.get(name)
        if raw is None:
            continue
        try:
            values[key] = int(raw)
        except (TypeError, ValueError):
            continue
    if "remaining" not in values:
        return None
    return str(headers.get("X-RateLimit-Resource") or "core"), values


def render_rate_limits(limits: Mapping[str, Mapping[str, int]]) -> str:
    """The API budget left after the sweep's last request, per resource, to measure what sweeps cost."""
    if not limits:
        return "GitHub API budget: no rate limit headers seen."
    parts = []
    for resource, values in sorted(limits.items()):
        text = f"{resource} {values['remaining']}"
        if "limit" in values:
            text += f" of {values['limit']}"
        text += " left"
        if "used" in values:
            text += f", {values['used']} used"
        if "reset" in values:
            text += f", resets {dt.datetime.fromtimestamp(values['reset'], UTC).strftime('%H:%M:%SZ')}"
        parts.append(text)
    return "GitHub API budget after this sweep's last request: " + "; ".join(parts) + "."


def spent_until(limits: Mapping[str, Mapping[str, int]]) -> tuple[str, str] | None:
    """(resource, reset as HH:MM:SSZ) for a resource whose budget the last response left at 0, else None."""
    for resource, values in sorted(limits.items()):
        if values.get("remaining") == 0 and "reset" in values:
            return resource, dt.datetime.fromtimestamp(values["reset"], UTC).strftime("%H:%M:%SZ")
    return None


class GitHub:
    def __init__(self, token: str, repo: str) -> None:
        self.repo = repo
        self.calls = 0
        # Rate limit resource ("core", "graphql") -> the newest response's values.
        self.rate_limits: dict[str, dict[str, int]] = {}
        # OLD_RUN_STATUSES status -> total_count of its created-before listing (old_runs).
        self.old_run_totals: dict[str, int] = {}
        self.headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "cmux-ci-queue-janitor",
        }

    def request(self, method: str, path: str, body: Any | None = None) -> Any:
        self.calls += 1
        data = json.dumps(body).encode() if body is not None else None
        headers = dict(self.headers)
        if data is not None:
            headers["Content-Type"] = "application/json"
        request = urllib.request.Request(API + path, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                self.note_rate_limit(response.headers)
                raw = response.read()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as error:
            self.note_rate_limit(error.headers)
            raise RuntimeError(f"{method} {path.split('?')[0]} failed ({error.code})") from error
        except urllib.error.URLError as error:
            raise RuntimeError(f"{method} {path.split('?')[0]} failed ({error.reason})") from error

    def note_rate_limit(self, headers: Any) -> None:
        found = read_rate_limit(headers)
        if found:
            self.rate_limits[found[0]] = found[1]

    def in_flight_runs(self) -> list[dict[str, Any]]:
        """In-flight runs, newest first per status, MAX_RUN_PAGES each."""
        runs: dict[int, dict[str, Any]] = {}
        listings = [({"status": status}, MAX_RUN_PAGES) for status in IN_FLIGHT_RUN_STATUSES]
        for filters, pages in listings:
            for page in range(1, pages + 1):
                query = urllib.parse.urlencode({**filters, "per_page": 100, "page": page})
                payload = self.request("GET", f"/repos/{self.repo}/actions/runs?{query}")
                batch = payload.get("workflow_runs") or []
                for run in batch:
                    runs[run["id"]] = run
                if len(batch) < 100:
                    break
        return list(runs.values())

    def old_runs(self, created_before: dt.datetime, band_start: dt.datetime) -> list[dict[str, Any]]:
        """The oldest runs of the band BAND_START..CREATED_BEFORE per OLD_RUN_STATUSES, and the oldest queued runs
        created before BAND_START (ghosts, cancelled from the listing alone).

        Each list is newest first and a created filter only cuts its top, so page 1 gives total_count and the last
        OLD_RUN_PAGES pages are read. GitHub answers a filtered list up to RUN_LIST_RESULT_CAP results, so a band
        holding more is narrowed from its young end (at most BAND_NARROWINGS times, one call each) until its oldest
        runs are reachable. Dry run 44288789127 read `created=<T` alone: 2,500 queued, the 30 runs it read were 10 h
        to 27 days old and held 1 stuck job, while the 11-17 flood's runs were never reached. old_run_totals keeps
        each listing's total_count for the summary."""
        found: dict[int, dict[str, Any]] = {}
        listings = [(status, band_start, created_before) for status in OLD_RUN_STATUSES] + [("queued", None, band_start)]
        for status, start, end in listings:
            for _ in range(BAND_NARROWINGS + 1):
                created = (stamp(start) + ".." + stamp(end)) if start else "<" + stamp(end)
                base = {"status": status, "created": created, "per_page": 100}
                first = self.request("GET", f"/repos/{self.repo}/actions/runs?{urllib.parse.urlencode({**base, 'page': 1})}")
                total = int(first.get("total_count") or 0)
                if total <= RUN_LIST_RESULT_CAP or start is None:
                    break
                end = start + (end - start) * (RUN_LIST_RESULT_CAP * 0.8 / total)
            self.old_run_totals[f"{status} {created}"] = total
            batches = [first.get("workflow_runs") or []]
            last = min(-(-total // 100), RUN_LIST_RESULT_CAP // 100)
            for page in range(last, max(1, last - OLD_RUN_PAGES), -1):
                query = urllib.parse.urlencode({**base, "page": page})
                batches.append(self.request("GET", f"/repos/{self.repo}/actions/runs?{query}").get("workflow_runs") or [])
            for batch in batches:
                for run in batch:
                    found[run["id"]] = run
        return list(found.values())

    def artifact_names(self, run_id: int, *, stop: str) -> list[str]:
        """The run's artifact names, page by page until one starts with `stop`."""
        names: list[str] = []
        for page in range(1, MAX_ARTIFACT_PAGES + 1):
            query = urllib.parse.urlencode({"per_page": 100, "page": page})
            payload = self.request("GET", f"/repos/{self.repo}/actions/runs/{run_id}/artifacts?{query}")
            batch = [str(item.get("name") or "") for item in payload.get("artifacts") or []]
            names.extend(batch)
            if len(batch) < 100 or any(name.startswith(stop) for name in batch):
                break
        return names

    def jobs(self, run_id: int) -> list[dict[str, Any]]:
        jobs: list[dict[str, Any]] = []
        for page in range(1, MAX_JOB_PAGES + 1):
            query = urllib.parse.urlencode({"filter": "latest", "per_page": 100, "page": page})
            payload = self.request("GET", f"/repos/{self.repo}/actions/runs/{run_id}/jobs?{query}")
            batch = payload.get("jobs") or []
            jobs.extend(batch)
            if len(batch) < 100:
                break
        return jobs

    def pull_requests(self, branches: Sequence[str]) -> dict[str, list[dict[str, Any]]]:
        owner, name = self.repo.split("/", 1)
        result: dict[str, list[dict[str, Any]]] = {}
        for start in range(0, len(branches), GRAPHQL_BATCH):
            chunk = list(branches[start:start + GRAPHQL_BATCH])
            query, variables = graphql_query(owner, name, chunk)
            response = self.request("POST", "/graphql", {"query": query, "variables": variables})
            if response.get("errors"):
                raise RuntimeError(f"GraphQL errors: {response['errors'][:1]}")
            result.update(parse_graphql_prs(response, chunk))
        return result

    def branch_runs(self, workflow_id: int, branch: str) -> list[dict[str, Any]]:
        """One page of a workflow's queued pull request runs on one branch: a parked run's possible holders."""
        query = urllib.parse.urlencode({"branch": branch, "event": "pull_request", "status": "queued",
                                        "per_page": 20})
        payload = self.request("GET", f"/repos/{self.repo}/actions/workflows/{workflow_id}/runs?{query}")
        return list(payload.get("workflow_runs") or [])

    def run(self, run_id: int) -> dict[str, Any]:
        return self.request("GET", f"/repos/{self.repo}/actions/runs/{run_id}")

    def cancel(self, run_id: int) -> None:
        self.request("POST", f"/repos/{self.repo}/actions/runs/{run_id}/cancel")

    def force_cancel(self, run_id: int) -> None:
        self.request("POST", f"/repos/{self.repo}/actions/runs/{run_id}/force-cancel")


def utc_now() -> dt.datetime:
    return dt.datetime.now(UTC)


def env_int(name: str, default: int) -> int:
    raw = (os.environ.get(name) or "").strip()
    return int(raw) if raw else default


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", default=os.environ.get("GH_REPO") or os.environ.get("GITHUB_REPOSITORY"))
    parser.add_argument("--dry-run", action="store_true",
                        default=(os.environ.get("DRY_RUN", "").lower() in {"1", "true", "yes"}))
    parser.add_argument("--threshold", type=int, default=None)
    parser.add_argument("--max-cancels", type=int, default=None)
    parser.add_argument("--pull-request-policy", default=os.environ.get("CI_PULL_REQUEST_SUITE", ""))
    parser.add_argument("--orphan-minutes", type=int, default=None)
    parser.add_argument("--max-orphan-cancels", type=int, default=None)
    parser.add_argument("--max-holder-cancels", type=int, default=None)
    parser.add_argument("--linux-job-reads", type=int, default=None)
    parser.add_argument("--max-linux-orphan-cancels", type=int, default=None)
    parser.add_argument("--workflows-dir", type=Path,
                        default=Path(__file__).resolve().parents[2] / ".github" / "workflows")
    parser.add_argument("--pool-load", type=Path, default=(
        Path(os.environ["POOL_LOAD_OUT"]) if os.environ.get("POOL_LOAD_OUT") else None),
        help="write this sweep's per-pool macOS demand here as JSON")
    parser.add_argument("--summary", type=Path, default=(
        Path(os.environ["GITHUB_STEP_SUMMARY"]) if os.environ.get("GITHUB_STEP_SUMMARY") else None))
    args = parser.parse_args(argv)

    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if not token or not args.repo:
        print("queue-janitor: GH_TOKEN and GH_REPO are required", file=sys.stderr)
        return 2
    try:
        threshold = args.threshold if args.threshold is not None else env_int("QUEUE_THRESHOLD", DEFAULT_THRESHOLD)
        max_cancels = args.max_cancels if args.max_cancels is not None else env_int("MAX_CANCELS", DEFAULT_MAX_CANCELS)
    except ValueError:
        print("queue-janitor: QUEUE_THRESHOLD and MAX_CANCELS must be integers", file=sys.stderr)
        return 2
    if threshold < 0 or not 0 <= max_cancels <= 25:
        print("queue-janitor: threshold must be >= 0 and max cancels within 0..25", file=sys.stderr)
        return 2
    try:
        orphan_minutes = (args.orphan_minutes if args.orphan_minutes is not None
                          else env_int("ORPHAN_MINUTES", DEFAULT_ORPHAN_MINUTES))
        max_orphan_cancels = (args.max_orphan_cancels if args.max_orphan_cancels is not None
                              else env_int("MAX_ORPHAN_CANCELS", DEFAULT_MAX_ORPHAN_CANCELS))
    except ValueError:
        print("queue-janitor: ORPHAN_MINUTES and MAX_ORPHAN_CANCELS must be integers", file=sys.stderr)
        return 2
    if orphan_minutes < MIN_ORPHAN_MINUTES or not 0 <= max_orphan_cancels <= MAX_ORPHAN_CANCELS_LIMIT:
        print(f"queue-janitor: orphan minutes must be >= {MIN_ORPHAN_MINUTES} and max orphan cancels "
              f"within 0..{MAX_ORPHAN_CANCELS_LIMIT}", file=sys.stderr)
        return 2
    try:
        linux_job_reads = (args.linux_job_reads if args.linux_job_reads is not None
                           else env_int("LINUX_JOB_READS", DEFAULT_LINUX_JOB_READS))
        max_linux_orphan_cancels = (args.max_linux_orphan_cancels if args.max_linux_orphan_cancels is not None
                                    else env_int("MAX_LINUX_ORPHAN_CANCELS", DEFAULT_MAX_LINUX_ORPHAN_CANCELS))
    except ValueError:
        print("queue-janitor: LINUX_JOB_READS and MAX_LINUX_ORPHAN_CANCELS must be integers", file=sys.stderr)
        return 2
    if not 0 <= linux_job_reads <= LINUX_JOB_READS_LIMIT or not 0 <= max_linux_orphan_cancels <= MAX_LINUX_ORPHAN_CANCELS_LIMIT:
        print(f"queue-janitor: linux job reads must be within 0..{LINUX_JOB_READS_LIMIT} and max linux orphan "
              f"cancels within 0..{MAX_LINUX_ORPHAN_CANCELS_LIMIT}", file=sys.stderr)
        return 2
    orphan_age = dt.timedelta(minutes=orphan_minutes)
    try:
        max_holder_cancels = (args.max_holder_cancels if args.max_holder_cancels is not None
                              else env_int("MAX_HOLDER_CANCELS", DEFAULT_MAX_HOLDER_CANCELS))
    except ValueError:
        print("queue-janitor: MAX_HOLDER_CANCELS must be an integer", file=sys.stderr)
        return 2
    if not 0 <= max_holder_cancels <= MAX_HOLDER_CANCELS_LIMIT:
        print(f"queue-janitor: max holder cancels must be within 0..{MAX_HOLDER_CANCELS_LIMIT}", file=sys.stderr)
        return 2

    github = GitHub(token, args.repo)
    now = utc_now()
    linux_only = linux_only_workflow_paths(args.workflows_dir)
    try:
        runs = github.in_flight_runs()
        jobs_by_run = {run["id"]: github.jobs(run["id"]) for run in runs if needs_jobs(run, linux_only, now)}
        # The oldest runs, past the newest pages: only the orphan search sees them, through the Linux pass.
        listed = {run["id"] for run in runs}
        old_only = [run for run in (github.old_runs(now - orphan_age, now - GHOST_QUEUED_RUN_AGE)
                                    if linux_job_reads else ())
                    if run["id"] not in listed]
        orphan_runs = runs + old_only
        # The Linux orphan pass: the oldest Linux-only (or old-only) runs' jobs, read only to find lost
        # assignments. They join the orphan search, never the macOS backlog plan, whose pools they do not hold.
        linux_jobs = {run["id"]: github.jobs(run["id"])
                      for run in linux_orphan_reads(orphan_runs, linux_only, min_age=orphan_age,
                                                    budget=linux_job_reads, now=now,
                                                    also={run["id"] for run in old_only})}
        # Orphans read only what is already fetched; their PR branches join
        # the one batched GraphQL lookup for the no-janitor label.
        found = find_orphans(orphan_runs, {**jobs_by_run, **linux_jobs}, min_age=orphan_age, now=now)
        orphans = [orphan for orphan in found if orphan.run["id"] not in linux_jobs]
        linux_orphans = [orphan for orphan in found if orphan.run["id"] in linux_jobs]
        orphans_all = orphans + linux_orphans
        # Parked runs are found in the listing; their holders are looked up per workflow and branch.
        parked = parked_pull_request_runs(runs, now=now)
        holders, holder_errors = (find_concurrency_holders(github, runs, now=now) if max_holder_cancels
                                  else ([], []))
        branches = sorted(set(branches_to_resolve(runs, jobs_by_run)) | set(orphan_branches(orphans_all, now))
                          | {str(h.run["head_branch"]) for h in holders})
        prs_by_branch = github.pull_requests(branches) if branches else {}
    except RuntimeError as error:
        print(f"queue-janitor: {error}", file=sys.stderr)
        print(render_rate_limits(github.rate_limits), file=sys.stderr)
        spent = spent_until(github.rate_limits)
        if spent is None:
            return 1
        # A spent budget is not a broken sweep: the rescue and janitor sweeps share the App token's 12,500 an hour,
        # and run 44278071524 failed on it (2026-11-18). Nothing was cancelled; the next sweep after the reset runs.
        skipped = f"## CI queue janitor\n\nSkipped: the token's {spent[0]} API budget is spent until {spent[1]}. " \
                  f"Nothing was read past the first refusal and nothing was cancelled.\n"
        print(skipped)
        if args.summary:
            with args.summary.open("a", encoding="utf-8") as handle:
                handle.write(skipped)
        return 0

    if args.pool_load:
        # Before any cancellation: pr_runner_pool.py wants the demand a new run
        # would queue behind, and the janitor's cancels are capped anyway.
        pool_settings = {key: os.environ.get(name, "") for name, key in POOL_SETTINGS_ENV.items()}
        # Owned pools on: one artifact listing per run that may hold one, for
        # the peak its marker declares. Off: no request at all.
        markers: dict[int, tuple[str, int, int]] = {}
        capability_markers: dict[int, tuple[str, int]] = {}
        if os.environ.get("PR_POOL_OWNED", "").strip() == "1":
            for run in runs:
                jobs = jobs_by_run.get(run.get("id"))
                if jobs is not None and may_hold_owned_pool(run, jobs) and marker_may_exist(run, jobs):
                    try:
                        names = github.artifact_names(
                            run["id"], stop=f"macos-pool-persistent-{run['id']}-{run.get('run_attempt') or 1}-")
                    except RuntimeError as error:
                        print(f"queue-janitor: owned-pool marker for run {run['id']}: {error}", file=sys.stderr)
                        continue
                    found = owned_marker(run, names)
                    if found:
                        markers[run["id"]] = found
                    capability = capability_marker(run, names)
                    if capability:
                        capability_markers[run["id"]] = capability
        snapshot = pool_load_snapshot(runs, jobs_by_run, now=now, settings=pool_settings, markers=markers,
                                      capability_markers=capability_markers)
        # Fleet labels no runner is taking jobs from; the workflow's alert step
        # (starved_labels.py) annotates them and keeps one issue per label.
        snapshot["starved"] = starved_labels.starved(runs, jobs_by_run, now=now)
        snapshot["unserved"] = starved_labels.unserved(runs, jobs_by_run, now=now)
        # Warm affinity on: which root runner kept a build of which main
        # commits (owned_warm_state.py). A failure leaves `warm` out, and the
        # picker then routes admission by the root label as before.
        if os.environ.get("OWNED_WARM", "").strip() == "1":
            try:
                snapshot["warm"] = owned_warm_state.sweep(PoolClient(token, args.repo), jobs_by_run, now)
            except Exception as error:  # noqa: BLE001 a routing hint never fails the sweep
                print(f"queue-janitor: owned warm state: {error}", file=sys.stderr)
        args.pool_load.write_text(json.dumps(snapshot, indent=2) + "\n", encoding="utf-8")

    plan = build_plan(
        runs, jobs_by_run, prs_by_branch,
        threshold=threshold, max_cancels=max_cancels, pull_request_policy=args.pull_request_policy,
        now=now,
    )

    results: dict[int, str] = {}
    failures = 0
    if not args.dry_run:
        results, failures = cancel_plan(github, plan.to_cancel())

    orphan_decisions = build_orphan_plan(
        orphans, prs_by_branch, max_cancels=max_orphan_cancels,
        exclude_ids={candidate.run["id"] for candidate in plan.to_cancel()}, now=now,
    )
    # The Linux-only runs' orphans under their own cap, with the same protections and order, lowered near the
    # budget floor.
    linux_cap = linux_cancel_cap(max_linux_orphan_cancels, github.rate_limits)
    orphan_decisions += build_orphan_plan(
        linux_orphans, prs_by_branch, max_cancels=linux_cap, exclude_ids=set(), now=now,
    )
    orphan_results: dict[int, str] = {}
    if not args.dry_run:
        orphan_results, orphan_failures = cancel_orphans(github, orphan_decisions)
        failures += orphan_failures

    # A holder is cancelled, then force-cancelled when the cancel leaves it in flight (cancel_orphans), under its
    # own cap: it holds a current head's required check, so it never waits behind the orphan cap.
    holder_decisions = build_orphan_plan(
        holders, prs_by_branch, max_cancels=max_holder_cancels,
        exclude_ids={candidate.run["id"] for candidate in plan.to_cancel()}
        | {d.orphan.run["id"] for d in orphan_decisions if d.action == "cancel"}, now=now,
    )
    holder_results: dict[int, str] = {}
    if not args.dry_run:
        holder_results, holder_failures = cancel_orphans(github, holder_decisions)
        failures += holder_failures

    summary = render_summary(plan, dry_run=args.dry_run, now=now, results=results)
    summary += render_orphan_summary(orphan_decisions, dry_run=args.dry_run, now=now, min_age=orphan_age,
                                     results=orphan_results)
    summary += render_holder_summary(holder_decisions, parked, dry_run=args.dry_run, now=now,
                                     errors=holder_errors, results=holder_results)
    alert = parked_alert(parked, now=now)
    if alert:
        print(alert)
    if linux_cap < max_linux_orphan_cancels:
        summary += f"\n_Linux orphan cap lowered from {max_linux_orphan_cancels} to {linux_cap}: the core budget is " \
                   f"near its floor of {LINUX_CANCEL_BUDGET_FLOOR}._\n"
    summary += f"\n_{len(runs)} in-flight runs, {len(jobs_by_run)} job listings, {len(branches)} PR branches, " \
               f"{len(orphans)} orphans, {len(linux_jobs)} Linux job listings, " \
               f"{len(linux_orphans)} Linux orphans, {github.calls} API calls._\n"
    if linux_job_reads:
        totals = ", ".join(f"{listing}: {total}" for listing, total in github.old_run_totals.items())
        ages = sorted(now - created for run_id in linux_jobs
                      if (created := parse_time(next(r for r in orphan_runs if r["id"] == run_id).get("created_at"))))
        span = f"created {format_age(ages[-1])} to {format_age(ages[0])} ago" if ages else "none"
        summary += f"\n_Linux pass: {len(old_only)} old runs past the newest pages (created-before totals: {totals}; " \
                   f"at most {RUN_LIST_RESULT_CAP} reachable each); read {len(linux_jobs)}, {span}._\n"
        stuck_runs = [(run_id, sum(1 for job in jobs if never_assigned(job))) for run_id, jobs in linux_jobs.items()]
        stuck_runs = [(run_id, count) for run_id, count in stuck_runs if count]
        if stuck_runs:
            urls = {run["id"]: run.get("html_url") for run in orphan_runs}
            summary += "\n_Read runs holding unassigned jobs: " + ", ".join(
                f"[{run_id}]({urls.get(run_id)}) ({count})" for run_id, count in stuck_runs[:15]) + "._\n"
        for pool, (count, proven, oldest) in sorted(stuck_by_pool(linux_jobs, {**jobs_by_run, **linux_jobs},
                                                                  min_age=orphan_age, now=now).items()):
            summary += f"\n_`{pool or '(no labels)'}`: {count} job(s) queued past the orphan age, oldest " \
                       f"{format_age(oldest)}; {proven} with a newer served job on the same labels, the rest wait " \
                       f"for {format_age(GHOST_QUEUED_RUN_AGE)}._\n"
    protected = linux_protected_runs(orphan_runs, linux_only, min_age=orphan_age, now=now)
    if protected:
        summary += f"\n_{len(protected)} Linux-only runs past the orphan age are protected, never read or cancelled: " \
                   + ", ".join(f"[{run['id']}]({run.get('html_url')}) ({orphan_protected_reason(run)})"
                               for run in protected[:20]) + "._\n"
    summary += f"\n_{render_rate_limits(github.rate_limits)}_\n"
    print(summary)
    if args.summary:
        with args.summary.open("a", encoding="utf-8") as handle:
            handle.write(summary)
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
