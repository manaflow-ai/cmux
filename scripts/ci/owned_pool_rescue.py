#!/usr/bin/env python3
"""Watch persistent macOS pools and recover eligible completed or non-PR runs.

An active run at an open pull request's current head is never cancelled.
Actions refuses re-runs while that run is active; retrying one job would also
retain its upstream placement output. Such a watch reports the limitation
and leaves the run intact. Completed refusals may still retry failed jobs.
Cancellation policies below apply only to non-PR runs or stale PR runs.

pr_runner_pool.py picks one pool per run. When that pool is owned (a
`glaeda-<class>-xcode-<version>` label, pr_runner_pool.persistent), the jobs
it names in `owned_jobs` take it and the rest take retry_runner (Blacksmith).
GitHub never re-routes a queued job: one on the owned pool waits for it
however long the pool stays busy. ci-owned-pool-rescue.yml runs this script
from the default branch, with Actions write, as one sweeper (SWEEP=1,
sweep()): it finds the runs placed on an owned pool by their fixed-name
markers and gives each a thread running follow(), the per-run watch described
below. A dispatch with a run's id (WATCH_RUN_ID) watches that run alone,
checked as a workflow_run event's run would be.

The script waits for ci.yml's `changes` job, which runs the picker. When the
picker chose a persistent pool, that job uploads a marker artifact
(`macos-pool-persistent-<run id>-<attempt>-<jobs>p<placed>-<pool>`, the counts and pool
for the janitor's count); no marker means the run is on an
ephemeral pool and the watch ends. Otherwise it watches the run's jobs until the
run finishes. If a job on the persistent pool is still queued with no runner
after the budget (CI_OWNED_POOL_RESCUE_SECONDS, 90 by default), it reports the
queue alarm. An active current-head PR is left intact. An eligible non-PR
run is cancelled, waited out, and re-run. The re-run is attempt 2, which runs `changes` again: the picker
places it like attempt 1 without queueing (pr_runner_pool.LAST_OWNED_ATTEMPT),
on the owned machines free now and Blacksmith for the rest. The sweeper finds
attempt 2 among the unfinished CI runs (owned_reruns()) and watches it the way
it watches attempt 1: it waits for `changes` and looks for attempt 2's own
marker (the marker name carries the attempt), because a macOS job gets its
label only after the picker has chosen, then for late-placement's. A job stuck
or refused there has its failed and cancelled jobs re-run on attempt 3, which
always takes Blacksmith.

An owned runner can also refuse a job it was handed: glaeda's job-started
hook exits 1 when the host is busy (its lock is held), and the job fails
within seconds, before any step of the workflow succeeds. GitHub does not
retry it, so the pull request would stay red until someone re-ran it. A job
on the persistent pool that failed within REFUSAL_SECONDS of starting, with
its runner setup step failed or no workflow step succeeded, counts as refused
(compile admission's `always()` metrics steps still succeed after a refusal).
A failed job that ran no step at all counts too, whatever its length: GitHub
fails a job whose runner went away only after 10 minutes ("The self-hosted
runner lost communication with the server"). A failed Select Xcode or Select
helper Xcode step also counts, without a time limit, because a missing pin is
a machine fault even when a helper build succeeded first. The watcher lets the rest of the
run finish, since GitHub re-runs no job of a run in progress and cancelling
it would kill every healthy sibling, then confirms the head has not moved and
re-runs its failed jobs. Only a non-PR run still going at the watch's end, or main's
full-suite run (whose failure would open main's red-CI issue), is cancelled
first.
That attempt 2 reuses attempt 1's outputs, so its owned jobs take the owned
labels again (a runner pinned on attempt 1 is not reused) and what already
passed (compile admission, say) is kept. A run on an owned pool is split across pools
anyway (per-job placement, CI_PR_POOL_OWNED_SPLIT), which is
sound only because both sides run the same Xcode: retry_runner is a macOS
26 pool on the lane's pin, the pin the owned label names, and on 2026-09-24
both the minis and Blacksmith's 6vcpu and 12vcpu macOS 26 images reported
Xcode 26.6 build 17F113. If those builds ever differ, re-run the whole run
here instead (rescue with failed_only=False).

glaeda's hook does not refuse a job for the mini's capacity: it waits, with
no limit, inside the runner's setup until the units and tokens the job needs
are free. A job on the persistent pool still in its runner's setup
SETUP_WAIT_SECONDS after it started is stuck like a queued one: once no
sibling is still running (or the watch is about to end), the run is cancelled
and re-run the same way. Until then the job is not accepted, so the watch goes
on.

Attempt 2 goes back to the fleet whoever started it: the failure
attribution's re-run after a machine failure, this rescue's after a refusal
or a stuck queue, or a person's. The job takes the owned label, not the mini
that failed it: a runner that lost communication is offline, and a busy
mini's gui runner stops listening. A person's re-run of a pull request (a code
failure) goes back to the minis on any attempt. Neither has a marker of its
own; the sweeper finds them among the unfinished CI runs (owned_reruns()) and
watches them like attempt 1, and a job stuck or refused there gets the bot's
next re-run, which every runs-on sends to retry_runner (Blacksmith) from
attempt 3 on, so a refusal costs two re-runs at most. cmux-next is the
exception: the bot's first re-run (attempt 2) already drops the stale placement
label and overflows to the free Blacksmith slot macos-placement found, else the
owned side label (claude-sr2, 2026-10-21: under saturation a second mini queue
cost a pull request another rescue window and its running jobs). The sweeper
still watches that attempt 2, since it stays on the minis when no slot was
free; one on Blacksmith has no job waiting on an owned label, so it is never
moved again. The sweeper stops after attempt 2 and cannot issue a redundant
attempt 4.

Dispatch runs (DISPATCH_WORKFLOW_PATHS) are watched the same way; see below
for the iOS workflows. A stuck dispatch run that
finished some other way (a newer dispatch in its concurrency group cancelled
it) is not re-run, since that would cancel the newer one. Its watch lasts
E2E_WATCH_LIMIT_SECONDS, since its test job queues only after a sibling wait
and a build.

Main's full-suite dispatch of ci.yml (ci-main-full-suite.yml, a
workflow_dispatch on main) is watched exactly like a pull request run:
pr_runner_pool.py may put it on an owned pool like a pull request, and its
`changes` job uploads the
same marker. It has no pull request, so in place of the pull request head it
checks main's HEAD: once main has moved past the run's commit, a stuck run is
cancelled but not re-run, because its completion makes
ci-main-full-suite.yml dispatch the newer HEAD, and a re-run would only queue
the older commit behind it in main's CI concurrency group. A refused job's
failed jobs are re-run whether or not main moved, so a fleet refusal never
leaves main's run red.

Dispatches of test-ios.yml and cmux-next-ios-kit.yml are watched exactly like an
E2E run (DISPATCH_WORKFLOW_PATHS). Their `runner` job runs ios_runner_pool.py,
which may put the iOS jobs on an owned pool with the glaeda-ios-sim capability
label, and uploads the same marker; from attempt 2 on every macOS job takes
its retry_runs_on, the Blacksmith pool. A job asking for a capability label no
idle mini carries waits like any other queued owned job, so it is moved after
the same budget. A simulator job the picker put on glaeda's sim-first label
(pr_runner_pool.SIM_FIRST_LABEL, `glaeda-sim-xcode-<version>`, requested
alone) is an owned job here too (job_pool()): queued past the budget, held in
its runner's setup for CPU units past SETUP_WAIT_SECONDS, or refused, it is
moved to retry_runs_on like a job on the pool label.

Runs of ios-screenshots.yml, iroh-release-gate.yml and cmux-next-dev-daily.yml
are not watched (CONTROLLER_GRANT_WORKFLOW_PATHS): their Mac jobs take a CI
controller grant (mac_grants.py's `cmux-mac`, or the per-run
`cmux-<run>-<attempt>-mac`), and none has a `runner` picker job or uploads a
marker any more (cmux#75690). The controller hands each job a one-job runner and
its label bound re-runs a job no Mac took, so that is the rescue for them; a
watch here would only wait for a picker that never runs.

Side-lane workflows (SIDE_WORKFLOW_PATHS) have no picker. On attempt 1 of a
trusted run (a same-repository pull request, or a push, schedule or
workflow_dispatch, whose code is this repository's own branch; see
TRUSTED_SIDE_EVENTS), their small macOS jobs take vars.CI_LIGHT_LANE_RUNNER
(the light minis' side label) or vars.CI_SIDE_LANE_RUNNER (the std minis'),
both glaeda-side-* labels that only the minis' non-root runners carry. Most
side lanes take the job's Blacksmith default on attempt 2 and later. cmux-next
keeps attempt 1 and a person's re-run on the owned side label and overflows
the bot's re-run (attempt 2 on), which follows its ten-minute queue budget or a
refusal, to a free Blacksmith slot. So the first job on an owned label marks the run as on a persistent
pool (a job behind a Linux gate appears once the gate ends). The watch stays
through run completion: a job behind a gate can be created after the first
owned job is accepted, and glaeda's runner hook can refuse it at that point.
A refused side-lane job gets the run's failed jobs
re-run; a stuck one gets the run cancelled and its failed and cancelled jobs
re-run, keeping the jobs that had already finished. That re-run takes the
lane's configured retry route, so the watch ends there or continues on
cmux-next's owned label. A
stuck run that finished some other way (a newer push cancelled it) is not
re-run. Its watch lasts SIDE_WATCH_LIMIT_SECONDS. A side-lane run that is not
a pull request has no head to move, like a dispatch. cmux-next.yml exists only
on the feat-cmux-next branch; its pull request and dispatch runs upload the
owned-pool-watch marker themselves, so the sweeper adopts them like a picker's
run. Its push runs upload none (they queue each Mac job in a group per branch),
and a cmux-next push run this rescue watches anyway (a dispatch with its run
id) is never cancelled because a newer push run exists; a refused job's failed
jobs are still re-run when no newer push run covers the branch.

Nightly builds (NIGHTLY_WORKFLOW_PATH) are watched like a side lane: there is
no picker, and attempt 1 of a push or schedule run on main puts
build-nightly-app on vars.CI_SEED_TRUSTED_POOL, the trusted owned pool
(glaeda-trusted-<class>-xcode-<version>, TRUSTED_LABEL), while every later
attempt takes Blacksmith. The trusted minis also seed DerivedData on every
push, so the job may wait behind a seed: its budget adds one QUEUE_ROUND_SECONDS
round. A stuck job gets the run cancelled and its failed and cancelled jobs
re-run; a refused one waits for the run to finish (the signing job is skipped
behind it) and then gets its failed jobs re-run. The run is not a pull request,
so in place of a head it checks for a newer nightly run on main that has not
finished: nightly.yml's concurrency group holds that run pending behind this
one, and a re-run would join the group and cancel it. With one, a stuck run is
cancelled and not re-run (so the newer run starts), and a refused one is left
as it is; the newer run builds main's newer HEAD.

A job stuck with no runner is not rescued while another job of its run is
running on a persistent runner, whatever the workflow: the rescue cancels the
whole run, which would move that job to Blacksmith too (#16463). The stuck
job waits until that job ends, and if the watch ends first, it stays queued
for the mini that frees up. A refused job, or one held in setup at the
watch's end, is still acted on as described above, running siblings or not.

A job's wait is measured from the later of its `created_at` and the first
time the watcher saw it queued, so a job record created before its `needs`
were met can never count as already past the budget.

It stops watching, doing nothing, when:
- owned pools are off (CI_PR_POOL_OWNED is not 1), before any API request;
- the run is not attempt 1 of a same-repository pull request run of ci.yml
  or a side-lane workflow, of a trusted non-PR run of a side-lane workflow, of
  main's full-suite dispatch of ci.yml, or of a dispatch in
  DISPATCH_WORKFLOW_PATHS;
- a side-lane run finished with no job on an owned label;
- on a re-run of failed jobs, no job runs on an owned label once
  late-placement, if it re-ran, has finished;
- on a full re-run, `changes` and late-placement finished without that
  attempt's markers;
- `changes` finished without a marker: the run is on an ephemeral pool.
  When ci.yml started the watch for late placement (LATE_PLACEMENT=1), it
  first waits for ci-macos.yml's late-placement job and follows the run if
  that job uploaded its marker (it moved jobs onto owned root runners);
- the run finished, or the watch limit passed.

Request budget: the reads use the workflow's existing token (READ_TOKEN,
which is the cmux-bot token when the workflow can mint one, otherwise
GITHUB_TOKEN). They never mint or fall back to the runner-routing App, so
polling cannot drain that installation's quota. Cancels and re-runs always
use GITHUB_TOKEN (GitHub.__doc__). A run on an ephemeral pool costs a jobs listing every
POLL_SECONDS until `changes` finishes (usually two or three) plus one artifact
listing. A run on a persistent pool adds a jobs listing every POLL_SECONDS
while one of its jobs waits for a runner and every IDLE_POLL_SECONDS otherwise,
about 30 in all for an hour-long run. A read that fails is retried
READ_ATTEMPTS times before the watch gives up; a failed cancel or re-run is
never retried.

A CI run's owned jobs may wait on purpose. pr_runner_pool.py puts a run on
an owned pool while its jobs are expected to start there no later than on
Blacksmith, and within CI_PR_POOL_QUEUE_ROUNDS job lengths (default 1, at
most MAX_QUEUE_ROUNDS). No idle machine is held for jobs a run creates later
(its shards): they join the label's queue behind whatever arrived meanwhile,
and the picker keeps that queue within machines x (1 + rounds) by every
run's peak. So any owned job of a CI run may wait up to about that long, and
its budget is the pool's expected wait plus a margin:
CI_OWNED_POOL_RESCUE_SECONDS plus QUEUE_ROUND_SECONDS per round
(queue_seconds(), 900 seconds by default, so 990 in all), under the watch limit so a stuck
job is still moved. With the rounds at 0 the picker takes an owned pool
only with machines free now, and the budget is the configured one. A
test-ios.yml run's picker queues by the same rounds, so it
gets the same allowance, on every attempt: a re-run of failed jobs queues on
the owned labels like attempt 1's jobs. The configured budget alone is an iOS
screenshots or side-lane run's (#14391: no picker; the side lanes share the
runners PR runs queue on, so they are moved to Blacksmith more often).
"""
from __future__ import annotations

import argparse
import base64
import dataclasses
import datetime as dt
import http.client
import json
import os
import re
import sys
import threading
import time
import urllib.error
import zipfile
import urllib.request
from collections.abc import Callable, Mapping, Sequence
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pr_runner_pool
from next_macos_cascade import owned_label_full, OWNED_HEALTH_QUEUE_SECONDS, _fleet_gates
from pr_runner_pool import MAX_QUEUE_ROUNDS, QUEUE_ROUND_MINUTES, nightly_dedicated, parse_queue_rounds, persistent  # noqa: E402

CI_WORKFLOW_PATH = ".github/workflows/ci.yml"
IOS_TEST_WORKFLOW_PATH = ".github/workflows/test-ios.yml"
IOS_SCREENSHOTS_WORKFLOW_PATH = ".github/workflows/ios-screenshots.yml"
IOS_KIT_WORKFLOW_PATH = ".github/workflows/cmux-next-ios-kit.yml"
IROH_RELEASE_GATE_WORKFLOW_PATH = ".github/workflows/iroh-release-gate.yml"
# The DEV publisher: its verify job takes a controller grant (`cmux-mac`).
CMUX_NEXT_DEV_DAILY_WORKFLOW_PATH = ".github/workflows/cmux-next-dev-daily.yml"
# workflow_dispatch runs watched as dispatch runs: each has a `runner` job
# (E2E_PICKER_JOB) that picks the pool and uploads the marker.
DISPATCH_WORKFLOW_PATHS = (IOS_TEST_WORKFLOW_PATH, IOS_KIT_WORKFLOW_PATH)
# Workflows whose Mac jobs take a CI controller grant instead of a picker's pool
# (mac_grants.py: `cmux-mac`, or the per-run `cmux-<run>-<attempt>-mac`). cmux#75690
# moved ios-screenshots.yml there and removed its `runner` job; the DEV daily's and
# the Iroh release gate's went the same way. No picker runs and no marker is
# uploaded, so the controller rescues them: it gives each job a one-job runner and
# its label bound re-runs a job no Mac took. target_from_event() leaves them to it.
# tests/test_ci_workflow_run_sources.py derives both lists' membership from each
# workflow's jobs (a marker-uploading `runner` job, or a grant label in runs-on).
CONTROLLER_GRANT_WORKFLOW_PATHS = (IOS_SCREENSHOTS_WORKFLOW_PATH, IROH_RELEASE_GATE_WORKFLOW_PATH,
                                   CMUX_NEXT_DEV_DAILY_WORKFLOW_PATH)
# Workflows whose picker may queue a run's jobs on an owned pool within
# CI_PR_POOL_QUEUE_ROUNDS (ios_runner_pool.py reads it since run 36136190497).
QUEUEING_WORKFLOW_PATHS = (CI_WORKFLOW_PATH, IOS_TEST_WORKFLOW_PATH)
# Side-lane workflows: no picker job. Their small macOS jobs take
# vars.CI_LIGHT_LANE_RUNNER or vars.CI_SIDE_LANE_RUNNER (glaeda-side-* labels)
# on attempt 1 of a trusted run, and their Blacksmith default from attempt 2 on.
# nightly.yml: no picker job either. build-nightly-app takes the trusted owned
# pool (vars.CI_SEED_TRUSTED_POOL) on attempt 1 of a push or schedule run on
# main, and Blacksmith on every later attempt.
NIGHTLY_WORKFLOW_PATH = ".github/workflows/nightly.yml"
NIGHTLY_EVENTS = frozenset({"push", "schedule"})
# The one job of a nightly run the watch judges (the visual gate must never
# cancel signing or notarization siblings).
NIGHTLY_APP_JOB = "build-nightly-app"
# nightly.yml's first job: attempt 1 of a nightly-next push asks for the nightly slot (NIGHTLY_SLOT_LABEL), and
# the rescue moves it when no slot takes it, so the re-run takes Blacksmith Linux. Every other job waits on it.
NIGHTLY_DECIDE_JOB = "decide"
# The trusted owned pool's labels: minis with no pull request runners, whose
# job-started hook admits only main's push and schedule jobs. Only nightly.yml's
# app build asks for one through this watch.
TRUSTED_LABEL = re.compile(r"glaeda-(?:root-)?trusted-(?:xl|std|light)-xcode-[0-9]+(?:\.[0-9]+)*")
# glaeda's nightly slot (glaeda#1684, runner.nightlySlot): one runner per mini that takes only nightly jobs, which
# nightly-next's build picker offers first (nightly_build_runner.NIGHTLY_SLOT_LABEL). main's copy of this watch (the
# one workflow_run runs) matches it through pr_runner_pool.LANE_LABEL; this copy matches it too.
NIGHTLY_SLOT_LABEL = re.compile(r"glaeda-(?:aws-)?nightly-(?:xl|std|light)-xcode-[0-9]+(?:\.[0-9]+)*")
# NEXT's all-nightly reservation is a set of labels rather than a normal
# persistent pool.  The app build can be queued on the reservation while the
# rest of the run is still healthy, so it must be visible to this rescue too.
# Keep the prefix here in sync with nightly_build_runner.py's declared
# NIGHTLY_ONLY_* labels; a new dedicated class remains covered without making
# the rescue depend on a second workflow checkout.
NIGHTLY_ONLY_LABEL_PREFIX = "glaeda-nightly-only-"


def nightly_owned_label(label: object) -> bool:
    """Whether a label is a NEXT nightly-owned route judged by the rescue."""
    value = str(label or "")
    return (bool(TRUSTED_LABEL.fullmatch(value)) or bool(NIGHTLY_SLOT_LABEL.fullmatch(value))
            or nightly_dedicated(value) or value.startswith(NIGHTLY_ONLY_LABEL_PREFIX))
# feat-cmux-next-only owned workflows the rescue leaves to a person. main's copy of this file is the one the
# workflow_run runs and holds the full UNRESCUED_WORKFLOW_PATHS; an entry here changes no behaviour (an unlisted
# workflow is already not watched) and only records the acknowledgement while main takes no merges.
# tests/test_ci_owned_pool_sources.py accepts an entry from either copy.
# Secretless Linux jobs moved from a hard-coded Blacksmith size to vars.RUNNER_POOLS.linux (cmux#30878): the
# pool reconciler keeps it on a live Linux member and the queue janitor re-runs jobs queued on a dead one, so
# nothing here is an owned Mac the rescue would move; its job timeout or a person's cancel clears a stuck run.
_POOL_READ_WHY = ("its secretless Linux jobs read vars.RUNNER_POOLS.linux (cmux#30878), which the pool reconciler keeps "
                  "on a live Linux member; the queue janitor re-runs a job queued on a dead one, and no owned Mac is "
                  "involved for the rescue to move")
UNRESCUED_WORKFLOW_PATHS = {
    ".github/workflows/punch-pair-staging.yml":
        "a manual feat-cmux-next measurement (RFD 0223 rows 5 and 8, workflow_dispatch only, nothing gates on it): "
        "its one pair job takes the owned side label only while CI_BLACKSMITH_MACOS is off (note-350) and the "
        "declared macos_26 pool otherwise, so a stuck or refused job ends at its 75-minute timeout and a person "
        "dispatches it again",
    ".github/workflows/auto-journey.yml":
        "a manual feat-cmux-next journey (lane broker dispatch, nothing gates on it): its one job takes the "
        "declared macos_26 pool, or the owned side label only while CI_BLACKSMITH_MACOS is off (note-350), so a "
        "stuck or refused job ends at its 90-minute timeout and the dispatcher re-dispatches it",
    ".github/workflows/first-user-journey-ios.yml":
        "feat-cmux-next only (main's copy only dispatches it), nightly and manual, no pull request: the walk asks "
        "the CI controller for its own per-run grant label (cmux-<run>-<attempt>-mac with one simulator), which no "
        "standing runner carries, so the controller's label bound (hq sched labels.go) re-runs a walk no Mac took",
    ".github/workflows/ios-reliability-matrix.yml":
        "feat-cmux-next only, with no copy on main to list in SIDE_WORKFLOW_PATHS yet: its phone cells take the kit "
        "lane's pick (an owned simulator mini) on attempt 1 and Blacksmith macOS 26 from attempt 2, so a stuck or "
        "refused job ends at its 60-minute timeout and a person's re-run lands on Blacksmith",
    ".github/workflows/ios-beta-testflight.yml":
        "dispatch only, by a person cutting a cmux β release candidate (rc/cnx-ios-builder, no copy on main): its "
        "archive takes the picker's fleet Xcode 27 label or the signer's ephemeral Mac, so a stuck or refused "
        "archive ends at its 90-minute timeout and the person re-runs the failed jobs or cuts the RC again",
    ".github/workflows/ios-review-gate.yml":
        "feat-cmux-next only: its reviewer-path legs take the review-gate lane's pick in plan (an owned simulator mini) on "
        "attempt 1 and Blacksmith macOS 26 from attempt 2, so a stuck or refused leg ends at its 120-minute timeout "
        "and a person's re-run lands on Blacksmith",
    ".github/workflows/ios-sim-screenshot-loop.yml":
        "feat-cmux-next only, informational (continue-on-error, not required): its loop job takes the owned side "
        "label on attempt 1 while CI_PR_POOL_OWNED is 1 and MACOS_RUNNER_26 or Blacksmith macOS 26 on a re-run, so "
        "a stuck or refused job ends at its 180-minute timeout and the next push or a person's re-run moves it",
    ".github/workflows/cloud-rd-link-readback.yml":
        "a manual feat-cmux-next readback: its one job takes the owned side label on attempt 1 while "
        "CI_PR_POOL_OWNED is 1 and the declared macos_26 pool on a re-run, so a stuck or refused job ends at its "
        "75-minute timeout and the person re-runs it on Blacksmith",
    ".github/workflows/gateway-e2e.yml":
        "a manual proof (the inference gateway on an owned Mac on the tailnet): its mac job holds the dev stack pair "
        "and must stay on an owned Mac to reach the subscription router, so a Blacksmith rescue could only fail it; "
        "its 45-minute timeout clears a stuck run and the person re-dispatches",
    ".github/workflows/backend.yml":
        "migrations-push-guard reads vars.RUNNER_POOLS.linux (cmux#30685, kept by #30761), which runner_pools.py "
        "keeps on a live Linux member, and it holds no secret; its job timeout or a person's cancel clears a stuck "
        "run (cancel-in-progress is false), and the deploy jobs take bounded Blacksmith routes the rescue does not "
        "act on",
    ".github/workflows/ci-artifact-transport.yml": _POOL_READ_WHY,
    ".github/workflows/ci-fast-guards.yml": _POOL_READ_WHY,
    ".github/workflows/ci-repo-variables.yml": _POOL_READ_WHY,
    ".github/workflows/cloud-vm-guest-install.yml": _POOL_READ_WHY,
    ".github/workflows/cloud-vm-image-bake.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-next-base-tier-kick.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-next-chromium-currency.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-next-crash-class.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-next-dev-kick.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-next-fast-gates.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-next-notices.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-next-perf-budgets.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-next-remote-daemon.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-next-web-bundles.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-tui-sdks.yml": _POOL_READ_WHY,
    ".github/workflows/cmux-tui-spec.yml": _POOL_READ_WHY,
    ".github/workflows/fleet-test-compile.yml": _POOL_READ_WHY,
    ".github/workflows/gallery-health.yml": _POOL_READ_WHY,
    ".github/workflows/indexnow.yml": _POOL_READ_WHY,
    ".github/workflows/ios-e2e.yml": _POOL_READ_WHY,
    ".github/workflows/ios-internal-nightly-trigger.yml": _POOL_READ_WHY,
    ".github/workflows/labels-sync.yml": _POOL_READ_WHY,
    ".github/workflows/mux.yml": _POOL_READ_WHY,
    ".github/workflows/pr-body-checks.yml": _POOL_READ_WHY,
    ".github/workflows/pr-checks.yml":
        "one advisory job (CI v2 step 6) that holds a pull-requests write token, so it takes a one-job VM: the "
        "Blacksmith (the CI_TRUSTED_RUNNER selector, or 4 vCPU for a fork), never an "
        "owned Mac; none of its steps can fail a pull request, and the next push or a re-run answers again",
    ".github/workflows/required-checks-drift.yml": _POOL_READ_WHY,
    ".github/workflows/risk-tier-tests.yml": _POOL_READ_WHY,
    ".github/workflows/signing-keychain-macos.yml": _POOL_READ_WHY,
    ".github/workflows/web-validation.yml": _POOL_READ_WHY,
    ".github/workflows/docs-only-fallback.yml":
        "its own gate is one small Linux job; it only calls ci.yml (and the other docs-only workflows) in the pull "
        "request's context when none started, and the rescue already watches each of those workflows' own runs; a "
        "called job stuck on a mini ends at its timeout and a person's re-run takes the declared fallback",
    ".github/workflows/punch-pair-staging.yml":
        "a manual feat-cmux-next measurement (RFD 0223 rows 5 and 8, workflow_dispatch only, nothing gates on it): its "
        "pair job takes the owned side label only while CI_BLACKSMITH_MACOS is off and the declared macos_26 pool "
        "otherwise, so a stuck or refused job ends at its 75-minute timeout and the person re-dispatches it",
}
SIDE_WORKFLOW_PATHS = frozenset({
    # cmux NEXT Stable: its UI tests, suites, perf and dry-run signing take the owned gui pool on attempt 1
    # and Blacksmith macOS on a re-run (stable-next.yml).
    ".github/workflows/stable-next.yml",
    ".github/workflows/agent-brands.yml",
    ".github/workflows/auth-refresh-tests.yml",
    ".github/workflows/cmux-next-base-autofix.yml",
    ".github/workflows/cmux-next-batch.yml",
    ".github/workflows/cmux-next-frame-pacing.yml",
    ".github/workflows/cmux-next-media.yml",
    ".github/workflows/cmux-next-pr-autofix.yml",
    ".github/workflows/cmux-next-shim-cpp.yml",
    # feat-cmux-next only; on attempt 1 its placement job (side_lane_placement.py) puts a Mac job on the
    # side label only while a side runner is idle, and uploads the owned-pool-watch marker when one is.
    ".github/workflows/cmux-next.yml",
    ".github/workflows/cmux-next-car-guards.yml",
    ".github/workflows/cmux-tui-artifacts.yml",
    ".github/workflows/cmux-tui.yml",
    ".github/workflows/cmux-rd-windows.yml",
    ".github/workflows/iroh-v2.yml",
    # The post-publish launch smoke's Mac job takes the side label on attempt 1.
    ".github/workflows/nightly-next-launch-smoke.yml",
    ".github/workflows/macos-cross-parity.yml",
    ".github/workflows/relay-tls.yml",
    ".github/workflows/reload-build.yml",
    ".github/workflows/remote-daemon.yml",
    ".github/workflows/terminal-hang-diagnostics.yml",
    ".github/workflows/test-feed-reply-providers.yml",  # feat-cmux-next only
    # feat-cmux-next's manual Cloud chat proof: both proof jobs take the owned gui pool on attempt 1 while
    # CI_PR_POOL_OWNED is 1, and a re-run takes the macos_26 pool.
    ".github/workflows/cloud-chat-proof.yml",
})
# Side workflows whose Mac jobs take an owned label on every attempt (feat-cmux-next only), so no
# re-run moves them off the minis (bot_rerun_leaves_owned()). This includes workflows whose
# CI_BLACKSMITH_MACOS-off fallback is CI_SIDE_LANE_RUNNER: unlike the historical side route,
# that expression has no github.run_attempt gate.
OWNED_EVERY_ATTEMPT_PATHS = frozenset({
    ".github/workflows/cmux-next-car-guards.yml",
    ".github/workflows/cmux-next-base-autofix.yml",
    ".github/workflows/cmux-next-pr-autofix.yml",
    ".github/workflows/cmux-rd-windows.yml",
    ".github/workflows/macos-cross-parity.yml",
})
# cmux-next is the side lane whose placement and retry route are minis-first;
# other side workflows keep their existing fallback policy.
CMUX_NEXT_WORKFLOW_PATH = ".github/workflows/cmux-next.yml"
OWNED_RERUN_WORKFLOW_PATHS = (CI_WORKFLOW_PATH, CMUX_NEXT_WORKFLOW_PATH, *sorted(OWNED_EVERY_ATTEMPT_PATHS))
# Events whose code is this repository's own: a push or schedule runs a branch
# of it, and a workflow_dispatch needs write access. A side-lane run of one of
# these is owned-eligible like a same-repository pull request. merge_group,
# workflow_run and pull_request_target are not: they can carry fork code.
TRUSTED_SIDE_EVENTS = frozenset({"push", "schedule", "workflow_dispatch"})
# The dispatch workflows' job that runs ios_runner_pool.py (or, in
# iroh-release-gate.yml, e2e_runner_pool.py).
E2E_PICKER_JOB = "runner"
# ci.yml's job that runs the pool picker; its jobs-API name (no `name:` override).
PICKER_JOB = "changes"
DEFAULT_BUDGET_SECONDS = 90
# Side lanes have a five-minute queue alarm. A queued job beyond this point is
# re-admitted so the placement job can try the next capable route instead of
# holding a workflow concurrency slot indefinitely.
QUEUE_ALARM_SECONDS = 5 * 60
SIDE_DEFAULT_BUDGET_SECONDS = QUEUE_ALARM_SECONDS
MIN_BUDGET_SECONDS = 30
MAX_BUDGET_SECONDS = 600
# A job's budget ends this long before the watch does (job_budget()): two
# looks, so the rescue fires while the watch still runs.
END_MARGIN_SECONDS = 60
# One round of queue on an owned pool: the longest job a queued job commonly
# waits behind, compile admission. Over 80 pull request runs on 2026-09-25 it
# took a median 638 s on the minis (p90 745 s) and a p90 893 s on Blacksmith.
QUEUE_ROUND_SECONDS = QUEUE_ROUND_MINUTES * 60
FIRST_LOOK_SECONDS = 45
POLL_SECONDS = 20
IDLE_POLL_SECONDS = 120
# Long enough for a compile-only pull request run and its consumers to queue.
WATCH_LIMIT_SECONDS = 60 * 60
# An E2E test job queues after a sibling wait (up to 35 min) and a build.
E2E_WATCH_LIMIT_SECONDS = 150 * 60
# A side lane's macOS job is created at once, or after a Linux gate, which can wait in a busy Linux queue; a watch that
# ended before the job existed would leave it on the fleet unwatched.
SIDE_WATCH_LIMIT_SECONDS = WATCH_LIMIT_SECONDS
READ_ATTEMPTS = 3
READ_RETRY_SECONDS = 10
MARKER_PREFIX = "macos-pool-persistent"
# ci-macos.yml's late-placement moved jobs after compile admission onto idle
# owned root runners (late_placement.py), and started this watch itself.
LATE_MARKER_PREFIX = "macos-pool-late"
LATE_JOB = "macos / late-placement"
# Compile admission: when a re-run of failed jobs runs it again, late-placement runs again after it.
ADMISSION_JOB = "macos / macOS compile admission"
# A cancelled run is only useful re-run: giving up leaves the pull request's
# run cancelled for good. A Mac job mid-compile has taken over 5 minutes to
# settle after a force-cancel (run 36074561333, 2026-09-24), so wait long, and
# force-cancel again while waiting.
CANCEL_WAIT_SECONDS = 20 * 60
FORCE_CANCEL_AFTER_SECONDS = 90
FORCE_CANCEL_AGAIN_SECONDS = 5 * 60
# A rescue may run this long past the watch's end, so a refusal found late
# in the watch still gets its cancel settled and its re-run.
RESCUE_GRACE_SECONDS = 25 * 60
# Kept back from the job timeout for checkout and the summary.
JOB_TIMEOUT_MARGIN_SECONDS = 5 * 60
# ci-owned-pool-rescue.yml's timeout-minutes: the longest watch (an E2E
# run's), its rescue grace, and the margin.
JOB_TIMEOUT_SECONDS = E2E_WATCH_LIMIT_SECONDS + RESCUE_GRACE_SECONDS + JOB_TIMEOUT_MARGIN_SECONDS
# Time kept back after a cancel settles, for the re-run request itself.
RERUN_MARGIN_SECONDS = 60
# A refused job fails within the runner's setup; a real failure of the first
# step after checkout takes longer than this, and one that does not is cheap to
# retry. glaeda's hook once waited up to 240 s inside that setup for the mini's
# capacity before refusing; it now waits with no limit (SETUP_WAIT_SECONDS
# covers that), so a refusal is the hook's other checks, which answer at once.
REFUSAL_SECONDS = 360
# The last attempt of the bot's own re-runs that may run on an owned pool
# (pr_runner_pool.LAST_OWNED_ATTEMPT): attempt 2 is placed like attempt 1. A
# person's re-run of a pull request (a code failure:
# pr_runner_pool.host_fault_retry()) goes back to the minis on any attempt and
# is watched whatever its attempt (owned_rerun()); the rescue's re-run of it is
# the bot's, on Blacksmith.
LAST_OWNED_ATTEMPT = 2
RESCUE_ACTOR = "github-actions[bot]"
# A cmux-next pull-request run can be re-placed while its current attempt is
# active.  Twenty minutes is long enough to absorb a normal owned-pool burst,
# while preventing a saturated label from holding the PR indefinitely.
OWNED_REPLACE_SECONDS = 20 * 60
CMUX_NEXT_LAST_PLACED_ATTEMPT = 3
CMUX_NEXT_PLACEMENT_JOB = "cmux-next macOS placement"
CMUX_NEXT_ATTEMPT_3_PLACEMENT = (
    "github.run_attempt == 1 || contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), "
    "github.triggering_actor)"
)


def owned_rerun(run: Mapping[str, Any]) -> bool:
    """A re-run of a CI run whose owned jobs go back to the minis, so it is watched like attempt 1: attempt 2,
    or a later one of a pull request someone other than github-actions[bot] started."""
    attempt = int(run.get("run_attempt") or 0)
    if attempt <= 1:
        return False
    actor = str((run.get("triggering_actor") or {}).get("login") or "")
    if run.get("path") in OWNED_EVERY_ATTEMPT_PATHS:
        # These side workflows keep their owned label on the rescue bot's
        # third attempt too. Follow that one extra attempt so a refused or
        # unclaimed mini job cannot sit queued after the first rescue; a
        # fourth bot attempt is outside this bounded rescue loop.
        return actor != RESCUE_ACTOR or attempt <= LAST_OWNED_ATTEMPT + 1
    if run.get("path") == CMUX_NEXT_WORKFLOW_PATH:
        # Manual side-lane reruns stay minis-first at any attempt. The bot's
        # second attempt takes a free Blacksmith slot, else the owned side label
        # (next_macos_cascade.retry_label); it is still watched, so a second long
        # queue on the minis moves once more as attempt three, which is not
        # watched again. On Blacksmith no job of it waits on an owned label.
        return actor != RESCUE_ACTOR or attempt <= LAST_OWNED_ATTEMPT
    return run.get("path") == CI_WORKFLOW_PATH and (attempt <= LAST_OWNED_ATTEMPT or (
        run.get("event") == "pull_request" and actor != RESCUE_ACTOR))
# The runner's own steps, which run before glaeda's hook decides.
SETUP_STEPS = frozenset({"Set up job", "Set up runner"})
XCODE_SELECTION_STEPS = frozenset({"Select Xcode", "Select helper Xcode"})
# glaeda's hook no longer refuses a job for the mini's capacity: it waits,
# with no limit, inside the runner's setup ("Set up runner") until the units
# and tokens it needs are free (glaeda CAPACITY_WAIT, 2026-09-28). A job still
# there this long after it started is stuck like a queued one and is moved the
# same way (Look "rescue"). A compile waiting for a canonical root normally
# waits for one running compile, about 7 minutes.
SETUP_WAIT_SECONDS = 15 * 60
MAX_JOB_PAGES = 3
# Main's full-suite dispatch (ci-main-full-suite.yml) runs ci.yml on this branch.
MAIN_BRANCH = "main"
API = "https://api.github.com"


def budget(value: str | None) -> int | None:
    """The queued-seconds budget from the variable, or None when it is invalid."""
    raw = (value or "").strip()
    if not raw:
        return DEFAULT_BUDGET_SECONDS
    try:
        seconds = int(raw)
    except ValueError:
        return None
    return seconds if MIN_BUDGET_SECONDS <= seconds <= MAX_BUDGET_SECONDS else None


def side_budget(value: str | None) -> int | None:
    """The side-lane queue budget, never shorter than the five-minute alarm."""
    if not (value or "").strip():
        return SIDE_DEFAULT_BUDGET_SECONDS
    parsed = budget(value)
    return None if parsed is None else max(QUEUE_ALARM_SECONDS, parsed)


def queue_seconds(rounds: str | None) -> int:
    """How long a CI run's owned job may wait on purpose: the pool's expected wait bound (CI_PR_POOL_QUEUE_ROUNDS).

    An invalid value makes the picker keep every run off the owned pools, so
    it adds nothing.
    """
    # parse_queue_rounds() clamps to MAX_QUEUE_ROUNDS, so the longest budget
    # (MAX_BUDGET_SECONDS + 2,700 s) stays under WATCH_LIMIT_SECONDS.
    return min(parse_queue_rounds(rounds) or 0, MAX_QUEUE_ROUNDS) * QUEUE_ROUND_SECONDS


def parse_time(value: object) -> dt.datetime | None:
    if not isinstance(value, str) or not value:
        return None
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def job_pool(job: Mapping[str, Any]) -> str | None:
    """The owned pool a job asked for, if any: a pull request pool, the trusted one or the sim-first label."""
    for label in job.get("labels") or []:
        if (persistent(str(label)) or nightly_owned_label(label) or pr_runner_pool.sim_first(str(label))):
            return str(label)
    return None


def nightly_control_label(label: object) -> bool:
    """Whether a nightly decide label is a fleet control runner.

    Control labels are configured repository variables, so the rescue cannot
    enumerate them. Treat only non-hosted, non-Blacksmith labels as fleet
    control labels; the nightly slot and trusted pools remain covered by their
    explicit matchers above.
    """
    value = str(label or "")
    return bool(value) and not value.startswith(("blacksmith-", "ubuntu-", "macos-", "windows-"))


def nightly_watched(job: Mapping[str, Any]) -> bool:
    """A job of a nightly run the watch judges: build-nightly-app, or any job on the trusted pool.

    nightly.yml's other owned-label jobs (the visual gate on a session runner)
    are not the watch's to rescue: cancelling the run for one that queues
    would kill the run's signing and notarization. The visual gate is placed
    only on an idle runner, and publication stops waiting for it at most 10
    minutes past the signed build (visual-gate-nightly-verdict), so a queued
    gate holds nothing.
    """
    return job.get("name") == NIGHTLY_APP_JOB or any(
        TRUSTED_LABEL.fullmatch(str(label)) or nightly_dedicated(str(label))
        for label in job.get("labels") or []) \
        or job.get("name") == NIGHTLY_DECIDE_JOB and any(
            nightly_owned_label(label) or nightly_control_label(label)
            for label in job.get("labels") or [])


def queued_pool(job: Mapping[str, Any], *, include_blacksmith_macos: bool = False) -> str | None:
    """The route a queued job is waiting on.

    Owned labels are the normal rescue scope. cmux-next's generated-files and
    other Mac jobs can land on a Blacksmith macOS label when no owned GUI or
    session runner is free; those are also re-admitted after the queue alarm.
    Linux and hosted jobs remain outside this rescue because their route has a
    different trust and capacity policy.
    """
    owned = job_pool(job)
    if owned:
        return owned
    if job.get("name") == NIGHTLY_DECIDE_JOB:
        for label in job.get("labels") or ():
            if nightly_control_label(label):
                return str(label)
    if include_blacksmith_macos:
        for label in job.get("labels") or ():
            label = str(label)
            if label.startswith("blacksmith-") and "macos" in label:
                return label
    return None


def waiting_for_runner(job: Mapping[str, Any]) -> bool:
    return job.get("status") == "queued" and not job.get("runner_name")


def in_setup(job: Mapping[str, Any]) -> bool:
    """A job its runner took that is still in the runner's setup, where glaeda's hook waits for capacity."""
    if job.get("status") != "in_progress":
        return False
    steps = [step for step in job.get("steps") or [] if isinstance(step, Mapping)]
    return any(step.get("name") in SETUP_STEPS and step.get("status") == "in_progress" for step in steps)


def setup_seconds(job: Mapping[str, Any], now: dt.datetime) -> float:
    """How long the job has been in its current setup step (glaeda's hook runs in "Set up runner")."""
    steps = [step for step in job.get("steps") or [] if isinstance(step, Mapping)]
    step = next((step for step in steps if step.get("name") in SETUP_STEPS and step.get("status") == "in_progress"),
                None)
    started = parse_time((step or {}).get("started_at")) or parse_time(job.get("started_at"))
    return 0.0 if started is None else max(0.0, (now - started).total_seconds())


def wait_start(job: Mapping[str, Any], first_seen: dt.datetime | None = None) -> dt.datetime | None:
    created = parse_time(job.get("created_at"))
    return max(filter(None, (created, first_seen)), default=None)


def queued_seconds(job: Mapping[str, Any], now: dt.datetime, first_seen: dt.datetime | None = None) -> float:
    since = wait_start(job, first_seen)
    return 0.0 if since is None else max(0.0, (now - since).total_seconds())


def long_owned_wait(target: "Target", job: Mapping[str, Any], now: dt.datetime,
                    first_seen: dt.datetime | None = None) -> bool:
    """Whether a cmux-next PR job has waited long enough to refresh placement."""
    label = queued_pool(job, include_blacksmith_macos=False)
    return (target.path == CMUX_NEXT_WORKFLOW_PATH and bool(target.pr_number)
            and target.attempt < CMUX_NEXT_LAST_PLACED_ATTEMPT
            and bool(label and label.startswith("glaeda-"))
            and queued_seconds(job, now, first_seen) >= OWNED_REPLACE_SECONDS)


def job_budget(job: Mapping[str, Any], budget_seconds: int, *, deadline: dt.datetime | None,
               floor_seconds: int | None, first_seen: dt.datetime | None = None) -> int:
    """A job's budget, cut so a job queued late is still judged before the watch ends.

    A CI run's budget includes the owned wait it may expect (queue_seconds()),
    and its shards appear about 11 minutes in; at 3 rounds a shard that got
    stuck would otherwise outlast the watch and never be moved. So a job
    waiting since `since` is rescued after at most deadline - since -
    END_MARGIN_SECONDS, and never before `floor_seconds` (the configured
    CI_OWNED_POOL_RESCUE_SECONDS).
    """
    since = wait_start(job, first_seen)
    if deadline is None or since is None:
        return budget_seconds
    left = int((deadline - since).total_seconds()) - END_MARGIN_SECONDS
    floor = budget_seconds if floor_seconds is None else min(floor_seconds, budget_seconds)
    return max(floor, min(budget_seconds, left))


def refused(job: Mapping[str, Any]) -> bool:
    """An owned runner's setup or Xcode pin failure, or a lost runner."""
    if not job_pool(job) or job.get("status") != "completed" or job.get("conclusion") != "failure":
        return False
    steps = [step for step in job.get("steps") or [] if isinstance(step, Mapping)]
    if not steps:
        # The runner ran nothing, not even "Set up job": GitHub failed a job whose
        # runner went away ("The self-hosted runner lost communication with the
        # server"), which it reports only after 10 minutes, so no length applies
        # (run 36420353579).
        return True
    # A helper build can precede Xcode selection, so neither elapsed time nor
    # earlier successful steps make a missing pin a source failure.
    if any(step.get("name") in XCODE_SELECTION_STEPS and step.get("conclusion") == "failure"
           for step in steps):
        return True
    started, completed = parse_time(job.get("started_at")), parse_time(job.get("completed_at"))
    if started is None or completed is None or (completed - started).total_seconds() > REFUSAL_SECONDS:
        return False
    # The hook runs inside the runner's own setup, so a failed setup step is a
    # refusal even when the job's `always()` steps still ran and succeeded.
    if any(step.get("name") in SETUP_STEPS and step.get("conclusion") == "failure" for step in steps):
        return True
    return not any(step.get("conclusion") == "success" and step.get("name") not in SETUP_STEPS
                   for step in steps)


def accepted(job: Mapping[str, Any], now: dt.datetime) -> bool:
    """An owned job its runner took and has not refused: past its setup and started over REFUSAL_SECONDS ago,
    or done."""
    if job.get("status") == "completed":
        return not refused(job)
    started = parse_time(job.get("started_at"))
    return job.get("status") == "in_progress" and not in_setup(job) and started is not None and \
        (now - started).total_seconds() > REFUSAL_SECONDS


def carried(job: Mapping[str, Any], attempt_started: dt.datetime | None = None) -> bool:
    """A job a re-run of failed jobs kept from an earlier attempt.

    GitHub's attempt-jobs response has no documented ``created_at`` field. When
    the workflow run supplies its API-backed attempt start, compare the job's
    start with that boundary; retain the receipt fallback for older callers.
    """
    if attempt_started is not None:
        started = parse_time(job.get("started_at"))
        return started is not None and started < attempt_started
    created, started = parse_time(job.get("created_at")), parse_time(job.get("started_at"))
    return created is not None and started is not None and started < created


def picker_finished(jobs: Sequence[Mapping[str, Any]], picker_job: str = PICKER_JOB) -> bool:
    picker = [job for job in jobs if job.get("name") == picker_job]
    return bool(picker) and all(job.get("status") == "completed" for job in picker)


def run_finished(jobs: Sequence[Mapping[str, Any]]) -> bool:
    return bool(jobs) and all(job.get("status") == "completed" for job in jobs)


@dataclasses.dataclass(frozen=True)
class Look:
    action: str  # "rescue" (cancel, re-run all), "refused" (re-run failed jobs) or "watch"
    reason: str
    waiting: bool = False  # a persistent-pool job has no runner yet


def setup_budget(job: Mapping[str, Any], now: dt.datetime, budget_seconds: int,
                 deadline: dt.datetime | None) -> float:
    """SETUP_WAIT_SECONDS, cut so a job that entered setup late is still judged before the watch ends (as
    job_budget() cuts a queued job's), and never below the queued budget."""
    if deadline is None:
        return SETUP_WAIT_SECONDS
    left = setup_seconds(job, now) + (deadline - now).total_seconds() - END_MARGIN_SECONDS
    return min(SETUP_WAIT_SECONDS, max(budget_seconds, left))


def assess(jobs: Sequence[Mapping[str, Any]], *, now: dt.datetime, budget_seconds: int,
           first_seen: Mapping[Any, dt.datetime] | None = None, deadline: dt.datetime | None = None,
           floor_seconds: int | None = None, allow_running_rescue: bool = False,
           judged: Callable[[Mapping[str, Any]], bool] | None = None,
           include_blacksmith_macos: bool = False,
           health_snapshot: Mapping[str, Any] | None = None,
           placement_wait: bool = False) -> Look:
    """One look at the judged jobs of a run on a persistent pool."""
    seen = first_seen or {}
    owned = [job for job in jobs if job_pool(job) and (judged is None or judged(job))]
    waiting = [job for job in jobs if queued_pool(job, include_blacksmith_macos=include_blacksmith_macos)
               and (judged is None or judged(job)) and waiting_for_runner(job)]
    budgets = {}
    for job in waiting:
        wait_budget = (OWNED_REPLACE_SECONDS if placement_wait and job_pool(job)
                       and str(job_pool(job)).startswith("glaeda-") else budget_seconds)
        budgets[id(job)] = job_budget(job, wait_budget, deadline=deadline, floor_seconds=floor_seconds,
                                      first_seen=seen.get(job.get("id")))
    stuck = [job for job in waiting if queued_seconds(job, now, seen.get(job.get("id"))) >= budgets[id(job)]]
    if include_blacksmith_macos:
        for job in waiting:
            label = job_pool(job)
            if (label and job not in stuck and owned_label_full(
                    health_snapshot, label, now,
                    queued_wait_s=queued_seconds(job, now, seen.get(job.get("id"))))):
                stuck.append(job)
                budgets[id(job)] = OWNED_HEALTH_QUEUE_SECONDS

    names = ", ".join(sorted(str(job.get("name") or job.get("id")) for job in stuck))
    # Rescuing normally cancels the whole run, so a job already running on a
    # persistent runner would die with the stuck one and move to Blacksmith
    # too (#16463). cmux-next's explicit rescue window is the overflow
    # boundary: move the run as the bot once a side job waits past budget even
    # when another side job is still running. Manual reruns stay minis-first;
    # the bot's rerun (attempt 2 on) is the overflow.
    on_mini = [job for job in owned if job.get("status") == "in_progress" and not in_setup(job)]
    if stuck and (allow_running_rescue or not on_mini):
        suffix = (" while another owned job is running; overflowing the queued side jobs"
                  if on_mini else " with no runner")
        return Look("rescue", f"{names} queued on {queued_pool(stuck[0], include_blacksmith_macos=include_blacksmith_macos)} for at least "
                              f"{min(budgets[id(job)] for job in stuck)}s{suffix}")
    settling = [job for job in owned if in_setup(job)]
    held = [job for job in settling if setup_seconds(job, now) >= setup_budget(job, now, budget_seconds, deadline)]
    # Cancelling the run would kill siblings still running (run 36198335113 lost five
    # shards that way to a refusal), so a job held in setup waits for them, as a
    # refusal does, until the watch is about to end.
    running = [job for job in jobs if job.get("status") == "in_progress" and not in_setup(job)]
    closing = deadline is not None and now >= deadline - dt.timedelta(seconds=END_MARGIN_SECONDS)
    if held and (not running or closing):
        names = ", ".join(sorted(str(job.get("name") or job.get("id")) for job in held))
        return Look("rescue", f"{names} waited in {job_pool(held[0])}'s runner setup for capacity for at least "
                              f"{SETUP_WAIT_SECONDS}s")
    turned_away = [job for job in owned if refused(job)]
    if turned_away:
        names = ", ".join(sorted(str(job.get("name") or job.get("id")) for job in turned_away))
        return Look("refused", f"{names} refused by {job_pool(turned_away[0])} at job start or Xcode selection")
    if stuck:
        return Look("watch", f"{names} queued on {queued_pool(stuck[0], include_blacksmith_macos=include_blacksmith_macos)} with no runner, but "
                             f"{len(on_mini)} job(s) of the run are running on a persistent runner", waiting=True)
    if waiting or settling:
        return Look("watch", f"{len(waiting)} job(s) waiting for a persistent runner, {len(settling)} in its setup",
                    waiting=True)
    return Look("watch", "no job is waiting for a persistent runner")


class Aborted(Exception):
    pass


def _headers(token: str) -> dict[str, str]:
    return {
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {token}",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "cmux-ci-owned-pool-rescue",
    }


class GitHub:
    """The Actions API. Reads may use `read_token`, writes always use `token`.

    The workflow supplies its existing cmux-bot token (or GITHUB_TOKEN) for
    both values. Keeping reads on that workflow token avoids minting the
    runner-routing App, whose installation quota is shared with the pickers.
    Cancels and re-runs keep GITHUB_TOKEN: a re-run's triggering actor must
    stay github-actions[bot], which ci-macos.yml's attempt-2 routing checks.
    An installation token lasts an hour and a watch may outlive it, so a 401
    on a read drops back to `token` for the rest of the watch. A 403 is a read
    the App may not make (branch_head needs contents, which it lacks): that
    one read uses `token`.
    """

    def __init__(self, token: str, repo: str, read_token: str = "") -> None:
        self.repo = repo
        self.headers = _headers(token)
        self.read_headers = _headers(read_token) if read_token else self.headers
        self._snapshot_client = pr_runner_pool.GitHub(read_token or token, repo)
        self._snapshot_lock = threading.Lock()
        self._snapshot_at: dt.datetime | None = None
        self._snapshot: Mapping[str, Any] | None = None

    def pool_snapshot(self, now: dt.datetime) -> Mapping[str, Any] | None:
        """Share one trusted janitor artifact read per minute across watches."""
        with self._snapshot_lock:
            if self._snapshot_at is None or (now - self._snapshot_at).total_seconds() >= 60:
                self._snapshot_at = now
                try:
                    self._snapshot = self._snapshot_client.snapshot(now=now)
                except (*READ_ERRORS, RuntimeError):
                    self._snapshot = None
            return _fleet_gates(self._snapshot, os.environ)


    def request(self, method: str, path: str, *, own_token: bool = False, body: Mapping | None = None) -> Any:
        headers = self.read_headers if method == "GET" and not own_token else self.headers
        data = json.dumps(body).encode() if body is not None else None
        request = urllib.request.Request(f"{API}/repos/{self.repo}{path}", method=method, headers=headers, data=data)
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                body = response.read()
                seen = getattr(response, "headers", None) or {}
                self.remaining = seen.get("X-RateLimit-Remaining") or self.remaining
                self.limit = seen.get("X-RateLimit-Limit") or self.limit
        except urllib.error.HTTPError as error:
            if error.code not in (401, 403) or headers is self.headers:
                raise
            if error.code == 403:
                # The installation lacks this read's permission: this one read goes on GITHUB_TOKEN.
                return self.request(method, path, own_token=True)
            self.read_headers = self.headers
            return self.request(method, path)
        return json.loads(body) if body else None

    remaining = ""  # the token's requests left this hour, from the last response
    limit = ""  # and its hourly limit

    def marked_runs(self, name: str, count: int, oldest: dt.datetime | None = None, pages: int = 1,
                    log: Callable[[str], None] = lambda message: None) -> list[tuple[int, dt.datetime | None]]:
        """Runs with an artifact named `name`, by artifact id, newest first, with when each was uploaded (sweep()).

        Reads up to `pages` pages of `count`, stopping at a short page or at
        one whose last marker is older than `oldest` by MARKER_ORDER_SKEW:
        the listing is ordered by id, which trails upload time by up to that
        much. A page that cannot be read ends the listing with what came
        before it, unless it is the first.
        """
        found = []
        for page in range(1, pages + 1):
            try:
                data = self.request("GET", f"/actions/artifacts?name={name}&per_page={count}&page={page}")
            except READ_ERRORS:
                if page == 1:
                    raise
                log(f"could not read page {page} of the {name} markers; using the first {page - 1}")
                return found
            items = (data or {}).get("artifacts") or []
            for item in items:
                run_id = int(((item or {}).get("workflow_run") or {}).get("id") or 0)
                if run_id:
                    found.append((run_id, parse_time(item.get("created_at"))))
            last = parse_time(items[-1].get("created_at")) if items else None
            if len(items) < count or oldest is None or last is None or last < oldest - MARKER_ORDER_SKEW:
                return found
        if oldest is not None:
            log(f"read {pages} pages of {name} markers without reaching {oldest:%H:%M}; older ones wait for a later tick")
        return found

    def run(self, run_id: int) -> Mapping[str, Any]:
        return self.request("GET", f"/actions/runs/{run_id}")

    def side_runs(self, since: dt.datetime, count: int) -> list[Mapping[str, Any]]:
        """Unmarked side runs across pages; partition only at GitHub's search cap."""
        found: dict[int, Mapping[str, Any]] = {}
        count = max(1, min(100, count))
        created = urllib.parse.quote(">=" + since.isoformat(), safe="")

        def scan(prefix: str, status: str) -> bool:
            # Filtered run searches expose at most 1,000 results. Usually the
            # repository listing is enough; per-workflow reads are a fallback
            # only when unrelated runs fill that window.
            for page in range(1, (1000 + count - 1) // count + 1):
                data = self.request("GET", f"{prefix}?status={status}"
                                    f"&created={created}&per_page={count}&page={page}") or {}
                runs = data.get("workflow_runs") or []
                for run in runs:
                    if not isinstance(run, Mapping) or run.get("path") not in SIDE_WORKFLOW_PATHS:
                        continue
                    at = parse_time(run.get("created_at"))
                    if at is None or at < since or not run.get("id"):
                        continue
                    if run.get("event") == "pull_request" or run.get("event") in TRUSTED_SIDE_EVENTS:
                        found[int(run["id"])] = run
                if len(runs) < count:
                    return False
            return True

        for status in ("queued", "in_progress"):
            if scan("/actions/runs", status):
                for workflow in sorted(SIDE_WORKFLOW_PATHS):
                    name = workflow.rsplit("/", 1)[-1]
                    scan(f"/actions/workflows/{name}/runs", status)
        return list(found.values())

    def owned_reruns(self, count: int) -> list[tuple[int, int]]:
        """(run id, attempt) of unfinished CI and cmux-next re-runs whose owned jobs go back to the minis
        (owned_rerun()): a re-run of failed jobs uploads no marker. GitHub lists a run as `queued` while a job of it waits for a
        runner, so both statuses are read."""
        found: list[tuple[int, int]] = []
        for workflow in OWNED_RERUN_WORKFLOW_PATHS:
            name = workflow.rsplit("/", 1)[-1]
            for status in ("queued", "in_progress"):
                data = self.request("GET", f"/actions/workflows/{name}/runs?status={status}&per_page={count}")
                found += [(int(run["id"]), int(run["run_attempt"])) for run in (data or {}).get("workflow_runs") or []
                          if isinstance(run, Mapping) and run.get("id") and owned_rerun(run)]
        return found

    def jobs(self, run_id: int, attempt: int) -> list[Mapping[str, Any]]:
        found: list[Mapping[str, Any]] = []
        for page in range(1, MAX_JOB_PAGES + 1):
            data = self.request("GET", f"/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100&page={page}")
            batch = [job for job in (data or {}).get("jobs") or [] if isinstance(job, Mapping)]
            found.extend(batch)
            if len(batch) < 100:
                break
        return found

    def has_artifact(self, run_id: int, prefix: str, pages: int = 5) -> bool:
        """Whether the run uploaded an artifact whose name starts with `prefix`."""
        for page in range(1, pages + 1):
            data = self.request("GET", f"/actions/runs/{run_id}/artifacts?per_page=100&page={page}")
            names = [str(item.get("name") or "") for item in (data or {}).get("artifacts") or []]
            if any(name.startswith(prefix) for name in names):
                return True
            if len(names) < 100:
                return False
        return False

    def pull(self, number: int) -> Mapping[str, Any]:
        return self.request("GET", f"/pulls/{number}")

    def pull_requests_for_commit(self, sha: str) -> list[Mapping[str, Any]]:
        """Find pull requests for a workflow run whose event payload lost its PR list.

        GitHub's ``workflow_runs`` and ``actions/runs/{id}`` responses can omit
        ``pull_requests`` after a PR is closed.  cmux-next is a PR workflow that
        still needs the normal head check before the owned-pool rescue may
        re-dispatch it, so recover the association from the run's exact commit.
        This uses the existing pull-requests read grant; no new token scope is
        needed.
        """
        if not sha:
            return []
        data = self.request("GET", f"/commits/{sha}/pulls")
        return [pull for pull in (data or []) if isinstance(pull, Mapping) and pull.get("number")]

    def newer_unfinished_runs(self, path: str, run_id: int, branch: str) -> list[int]:
        """Ids of `path`'s runs on `branch` newer than `run_id` that wait behind it (one request).

        Pending runs only: nightly.yml's `full` group never cancels in
        progress, so a newer push, daily-schedule or full dispatch run waits
        there as `pending` while this run holds the group, and a re-run of this
        run would cancel it. The six-hourly cache seed runs in its own
        cancel-in-progress group and is never pending, so it does not count.
        (A seed-only or fast dispatch pending in its own group behind another
        of its kind still counts: a missed rescue, not a cancelled build.)
        """
        workflow = path.rsplit("/", 1)[-1]
        data = self.request("GET", f"/actions/workflows/{workflow}/runs?branch={branch}&per_page=20")
        return sorted(int(run.get("id") or 0) for run in (data or {}).get("workflow_runs") or []
                      if isinstance(run, Mapping) and int(run.get("id") or 0) > run_id
                      and run.get("status") == "pending")

    def newer_push_runs(self, path: str, run_id: int, branch: str) -> list[int]:
        """Ids of `path`'s push runs on `branch` newer than `run_id` and not cancelled (one request)."""
        workflow = path.rsplit("/", 1)[-1]
        data = self.request("GET", f"/actions/workflows/{workflow}/runs?branch={branch}&event=push&per_page=20")
        return sorted(int(run.get("id") or 0) for run in (data or {}).get("workflow_runs") or []
                      if isinstance(run, Mapping) and int(run.get("id") or 0) > run_id
                      and run.get("event") == "push" and run.get("conclusion") != "cancelled")

    def branch_head(self, branch: str) -> str:
        return str(((self.request("GET", f"/branches/{branch}") or {}).get("commit") or {}).get("sha") or "")

    def workflow_file(self, path: str, ref: str) -> str:
        """Read a workflow at the run's head, without assuming the default branch copy."""
        encoded = (self.request("GET", f"/contents/{urllib.parse.quote(path, safe='/')}?ref={urllib.parse.quote(ref)}")
                   or {}).get("content") or ""
        return base64.b64decode("".join(str(encoded).split())).decode("utf-8") if encoded else ""

    def cancel(self, run_id: int) -> None:
        self.request("POST", f"/actions/runs/{run_id}/cancel")

    def force_cancel(self, run_id: int) -> None:
        self.request("POST", f"/actions/runs/{run_id}/force-cancel")

    def rerun(self, run_id: int, next_attempt: int) -> None:
        self.request("POST", f"/actions/runs/{run_id}/rerun")

    def rerun_failed(self, run_id: int, next_attempt: int) -> None:
        self.request("POST", f"/actions/runs/{run_id}/rerun-failed-jobs")

    def rerun_job(self, run_id: int, job_id: int, next_attempt: int) -> None:
        """Re-run a completed placement job and its dependent jobs."""
        self.request("POST", f"/actions/jobs/{job_id}/rerun")

@dataclasses.dataclass
class Target:
    run_id: int
    attempt: int
    head_sha: str
    pr_number: int  # 0 for an E2E dispatch, which has no pull request
    e2e: bool = False  # a dispatch of DISPATCH_WORKFLOW_PATHS, watched as an E2E run
    path: str = CI_WORKFLOW_PATH
    # This attempt is a full re-run: `changes` runs again and picks a pool,
    # so it is watched the attempt-1 way (picker, then marker).
    full_rerun: bool = False
    side: bool = False  # a side-lane workflow (SIDE_WORKFLOW_PATHS): no picker job
    main: bool = False  # main's full-suite dispatch of ci.yml: no pull request, main's HEAD instead
    # A push or schedule run of nightly.yml on main (watched as a side lane,
    # against main's HEAD).
    nightly: bool = False
    # ci.yml started this watch because late-placement may move jobs onto owned
    # root runners after compile admission (LATE_PLACEMENT=1); the picker placed none.
    late: bool = False
    attempt_started_at: dt.datetime | None = None
    # A side lane's push run: its branch. Push runs of a side lane may each hold
    # their own concurrency group, so a newer push does not cancel this one.
    push_branch: str = ""
    # Preserve the triggering event for delivery workflows' failover policy.
    event: str = ""
    # Shared workflows identify delivery runs in their API run title.
    name: str = ""
    display_title: str = ""

    @property
    def picker_job(self) -> str:
        return E2E_PICKER_JOB if self.e2e else PICKER_JOB

    @property
    def watch_limit(self) -> int:
        if self.side:
            return SIDE_WATCH_LIMIT_SECONDS
        return E2E_WATCH_LIMIT_SECONDS if self.e2e else WATCH_LIMIT_SECONDS


def is_delivery_target(target: Target) -> bool:
    """Runs that build or publish a feed must not lose started work to queue rescue."""
    if target.nightly:
        return True
    if target.path in (NIGHTLY_WORKFLOW_PATH, CMUX_NEXT_DEV_DAILY_WORKFLOW_PATH):
        return not target.event or target.event not in {"pull_request", "pull_request_target", "merge_group"}
    return (target.path == CMUX_NEXT_WORKFLOW_PATH and target.event in TRUSTED_SIDE_EVENTS
            and any(title.startswith("cmux NEXT DEV daily · ")
                    for title in (target.name, target.display_title)))


def never_fails_over(path: str, event: str | None) -> bool:
    """Delivery-triggered runs never fail over; an absent event is delivery."""
    return not event or event in {"delivery", "repository_dispatch", "workflow_run", "workflow_call"}


def controller_grant_reason(path: str) -> str:
    """Why a run of a CONTROLLER_GRANT_WORKFLOW_PATHS workflow is not watched here."""
    return (f"{path} takes a CI controller grant, not a pool picker: it has no `{E2E_PICKER_JOB}` job and "
            "uploads no marker, and the controller's label bound re-runs a job no Mac took")


def target_from_event(event: Mapping[str, Any], repository: str) -> Target | str:
    """The CI, E2E, iOS or nightly run to watch, or why this event is not one."""
    run = event.get("workflow_run") or {}
    path = run.get("path")
    if path == NIGHTLY_WORKFLOW_PATH:
        return nightly_target(run, repository)
    if path in CONTROLLER_GRANT_WORKFLOW_PATHS:
        return controller_grant_reason(path)
    side = path in SIDE_WORKFLOW_PATHS
    if path != CI_WORKFLOW_PATH and path not in DISPATCH_WORKFLOW_PATHS and not side:
        return (f"started by {path or 'an unknown workflow'}, not {CI_WORKFLOW_PATH}, {NIGHTLY_WORKFLOW_PATH}, "
                f"a side-lane workflow or one of {', '.join(DISPATCH_WORKFLOW_PATHS)}")
    e2e = path in DISPATCH_WORKFLOW_PATHS
    attempt_started = parse_time(run.get("run_started_at") or run.get("created_at"))
    on_main = (path == CI_WORKFLOW_PATH and run.get("event") == "workflow_dispatch"
            and run.get("head_branch") == MAIN_BRANCH)
    # test-ios.yml also runs for pull requests: watched as an E2E run, but
    # against its pull request's head like a CI run.
    ios_pull = path in (IOS_TEST_WORKFLOW_PATH, IOS_KIT_WORKFLOW_PATH) and run.get("event") == "pull_request"
    kit_push = path == IOS_KIT_WORKFLOW_PATH and run.get("event") == "push"
    expected = "workflow_dispatch" if e2e else "pull_request"
    # A side lane's trusted non-PR run (push, schedule, dispatch) is watched too.
    side_trusted = side and run.get("event") in TRUSTED_SIDE_EVENTS
    if run.get("event") != expected and not on_main and not ios_pull and not kit_push and not side_trusted:
        what = f"{expected} or a dispatch on {MAIN_BRANCH}" if path == CI_WORKFLOW_PATH else expected
        return f"a {run.get('event') or 'unknown'} run of {path}, not a {what}"
    head = (run.get("head_repository") or {}).get("full_name") or ""
    if head.casefold() != repository.casefold():
        return "a fork head; forks never take a persistent pool"
    attempt = int(run.get("run_attempt") or 0)
    if attempt != 1 and not (run.get("status") == "completed" and run.get("conclusion") == "failure"):
        return f"attempt {attempt}; its first attempt's watch follows it"
    if e2e and not ios_pull:
        # Kit push runs have branch-scoped concurrency just like the other
        # push lanes. Keep their branch so a rescue cannot replace a newer
        # push while the older run is stalled in the owned-pool queue.
        push_branch = str(run.get("head_branch") or "") if kit_push else ""
        return Target(int(run["id"]), attempt, str(run.get("head_sha") or ""), 0, e2e=True,
                      path=str(path), attempt_started_at=attempt_started, push_branch=push_branch,
                      event=str(run.get("event") or ""),
                      name=str(run.get("name") or ""), display_title=str(run.get("display_title") or ""))
    if on_main:
        return Target(int(run["id"]), attempt, str(run.get("head_sha") or ""), 0, path=str(path), main=True,
                      attempt_started_at=attempt_started, event=str(run.get("event") or ""),
                      name=str(run.get("name") or ""), display_title=str(run.get("display_title") or ""))
    if side_trusted:
        # No pull request: no head to re-check (pull_moved), like a dispatch.
        push_branch = str(run.get("head_branch") or "") if run.get("event") == "push" else ""
        return Target(int(run["id"]), attempt, str(run.get("head_sha") or ""), 0, side=True, path=str(path),
                      attempt_started_at=attempt_started, push_branch=push_branch, event=str(run.get("event") or ""),
                      name=str(run.get("name") or ""), display_title=str(run.get("display_title") or ""))
    pulls = [pr for pr in run.get("pull_requests") or [] if isinstance(pr, Mapping) and pr.get("number")]
    if len(pulls) != 1:
        return "the run does not name exactly one pull request"
    return Target(int(run["id"]), attempt, str(run.get("head_sha") or ""), int(pulls[0]["number"]),
                  e2e=e2e, side=side, path=str(path), attempt_started_at=attempt_started, event=str(run.get("event") or ""),
                  name=str(run.get("name") or ""), display_title=str(run.get("display_title") or ""))


def recover_cmux_next_pull(client: GitHub, run: Mapping[str, Any], sleep: Callable[[float], None],
                           log: Callable[[str], None]) -> Mapping[str, Any]:
    """Restore omitted PR metadata on cmux-next run events before target parsing."""
    if (run.get("path") == CMUX_NEXT_WORKFLOW_PATH and run.get("event") == "pull_request"
            and len(run.get("pull_requests") or []) != 1):
        pulls = read(lambda: client.pull_requests_for_commit(str(run.get("head_sha") or "")), sleep, log)
        if pulls:
            return {**run, "pull_requests": pulls}
    return run


def nightly_target(run: Mapping[str, Any], repository: str) -> Target | str:
    """Attempt 1 of main push/schedule or nightly-next push, from this repository."""
    if run.get("event") not in NIGHTLY_EVENTS:
        return f"a {run.get('event') or 'unknown'} run of {NIGHTLY_WORKFLOW_PATH}, not a push or schedule"
    if run.get("head_branch") not in (MAIN_BRANCH, "nightly-next") or (run.get("head_branch") == "nightly-next" and run.get("event") != "push"):
        return f"a run of {NIGHTLY_WORKFLOW_PATH} on {run.get('head_branch') or 'an unknown branch'}, not a trusted nightly event"
    head = (run.get("head_repository") or {}).get("full_name") or ""
    if head.casefold() != repository.casefold():
        return "a fork head; forks never take a persistent pool"
    attempt = int(run.get("run_attempt") or 0)
    if attempt != 1:
        return f"attempt {attempt}; its first attempt's watch follows it"
    return Target(int(run["id"]), attempt, str(run.get("head_sha") or ""), 0, path=NIGHTLY_WORKFLOW_PATH,
                  side=True, nightly=True, push_branch=str(run["head_branch"]), event=str(run.get("event") or ""),
                  name=str(run.get("name") or ""), display_title=str(run.get("display_title") or ""))


def marker_name(target: Target) -> str:
    """The marker's name up to its jobs and pool, which only the janitor reads."""
    return f"{MARKER_PREFIX}-{target.run_id}-{target.attempt}-"


def late_marker_name(target: Target) -> str:
    """The marker late-placement uploads when it moved jobs onto owned root runners."""
    return f"{LATE_MARKER_PREFIX}-{target.run_id}-{target.attempt}"


READ_ERRORS = (urllib.error.URLError, http.client.HTTPException, OSError, ValueError, zipfile.BadZipFile)


def read(call: Callable[[], Any], sleep: Callable[[float], None], log: Callable[[str], None]) -> Any:
    """A GET, retried: one transient error must not end the watch it exists for."""
    for attempt in range(1, READ_ATTEMPTS + 1):
        try:
            return call()
        except READ_ERRORS as error:
            if attempt == READ_ATTEMPTS:
                raise
            log(f"read failed ({error}); retrying")
            sleep(READ_RETRY_SECONDS * attempt)
    raise AssertionError("unreachable")


def watch(api: GitHub, target: Target, *, budget_seconds: int,
          now: Callable[[], dt.datetime], sleep: Callable[[float], None],
          log: Callable[[str], None], deadline: dt.datetime | None = None,
          floor_seconds: int | None = None) -> tuple[str, str]:
    """Watch until a stop, a rescue or `deadline`. Returns (outcome, reason).

    A job's budget is cut to end before `deadline`, never below
    `floor_seconds` (job_budget()).

    One deadline covers every attempt a job watches (main()), so attempt 2
    cannot stretch the job past its timeout.
    """
    if deadline is None:
        deadline = now() + dt.timedelta(seconds=target.watch_limit)
    # sleep-ok: the poll's first interval; no job can wait long enough to rescue before it, and a look costs quota
    sleep(FIRST_LOOK_SECONDS)
    looks = 0
    on_persistent = False
    picker_marker: bool | None = None
    first_seen: dict[Any, dt.datetime] = {}
    while True:
        looks += 1
        jobs = read(lambda: api.jobs(target.run_id, target.attempt), sleep, log)
        # Nightly signing/notarization must never be cancelled for a visual or
        # other sibling gate. Only the app build and trusted-pool jobs drive
        # the nightly rescue decision.
        watched = [job for job in jobs if nightly_watched(job)] if target.nightly else jobs
        if not on_persistent and target.side:
            # No picker: a job that asks for an owned label is the choice. A
            # gated job appears once its Linux gate ends.
            if any(queued_pool(job, include_blacksmith_macos=target.path == CMUX_NEXT_WORKFLOW_PATH)
                   for job in jobs):
                on_persistent = True
                log("a side-lane job asked for a persistent pool")
            elif run_finished(jobs):
                return "stop", "no job of the run asked for a persistent pool"
        elif not on_persistent and target.attempt > 1 and not target.full_rerun:
            # A re-run of failed jobs: no `changes` job, no marker. Follow it
            # if a job asks for an owned pool. When it runs compile admission
            # again, late-placement runs after it and may move the jobs after
            # admission onto one, so its marker decides; otherwise the first
            # look that lists jobs does.
            late = next((job for job in jobs if job.get("name") == LATE_JOB
                         and not carried(job, target.attempt_started_at)), None)
            if any(queued_pool(job, include_blacksmith_macos=target.path == CMUX_NEXT_WORKFLOW_PATH)
                   for job in jobs):
                on_persistent = True
                log("a re-run job asked for a persistent pool")
            elif late is not None and late.get("status") == "completed":
                if late.get("conclusion") != "success" or not read(
                        lambda: api.has_artifact(target.run_id, late_marker_name(target)), sleep, log):
                    return "stop", "late placement moved no job onto a persistent pool"
                log("late placement moved jobs onto a persistent pool")
                on_persistent = True
            elif jobs and (run_finished(jobs) or late is None and not any(
                    job.get("name") == ADMISSION_JOB and not carried(job, target.attempt_started_at) for job in jobs)):
                return "stop", "no job of this attempt asked for a persistent pool"
        elif not on_persistent:
            if picker_finished(jobs, target.picker_job):
                if picker_marker is None:
                    picker_marker = bool(read(lambda: api.has_artifact(target.run_id, marker_name(target)),
                                              sleep, log))
                if picker_marker:
                    log("the picker chose a persistent pool")
                    on_persistent = True
                elif not target.late:
                    return "stop", "the run is on an ephemeral pool"
                elif picker_finished(jobs, LATE_JOB):
                    if not read(lambda: api.has_artifact(target.run_id, late_marker_name(target)), sleep, log):
                        return "stop", "late placement moved no job onto a persistent pool"
                    log("late placement moved jobs onto a persistent pool")
                    on_persistent = True
                elif run_finished(jobs):
                    return "stop", "the run finished on an ephemeral pool"
            elif run_finished(jobs):
                return "stop", "the run finished before the pool choice"
        # Waiting for compile admission and late placement: nothing can be stuck yet.
        interval = POLL_SECONDS if on_persistent or picker_marker is None else IDLE_POLL_SECONDS
        if on_persistent:
            finished = run_finished(jobs) and \
                read(lambda: api.run(target.run_id), sleep, log).get("status") == "completed"
            if finished and not any(refused(job) for job in watched):
                return "stop", "the run finished"
            seen_at = now()
            for job in watched:
                if job_pool(job) and waiting_for_runner(job):
                    first_seen.setdefault(job.get("id"), seen_at)
            health = None
            if target.side and not target.nightly and not (target.path == CMUX_NEXT_WORKFLOW_PATH and target.pr_number) and any(
                    job_pool(job) and waiting_for_runner(job)
                    and queued_seconds(job, seen_at, first_seen.get(job.get("id"))) >= OWNED_HEALTH_QUEUE_SECONDS
                    for job in jobs):
                health = api.pool_snapshot(seen_at)
            look = assess(jobs, now=seen_at, budget_seconds=budget_seconds, first_seen=first_seen,
                          deadline=deadline, floor_seconds=floor_seconds,
                          allow_running_rescue=target.side and not target.nightly,
                          judged=nightly_watched if target.nightly else None,
                          include_blacksmith_macos=target.side and not target.nightly,
                          health_snapshot=health,
                          placement_wait=target.path == CMUX_NEXT_WORKFLOW_PATH and bool(target.pr_number))
            if look.action == "refused" and not finished and seen_at < deadline and not target.main and target.path != IOS_KIT_WORKFLOW_PATH:
                # GitHub re-runs no job of a run still in progress (403 "already
                # running", for one job or the failed ones), and cancelling
                # the run to re-run it killed every healthy sibling (run
                # 36198335113: two refused app-host shards cost five running
                # shards and the CLI product tests, all re-run on Blacksmith).
                # Let the siblings finish; active current-head PRs also stay intact
                # at the deadline. Eligible non-PR runs retain their cancel policy.
                # Main's run still cancels at once: a run that ends in failure
                # makes ci-main-full-suite.yml open the red-CI issue before
                # the re-run starts, and a cancelled one does not.
                log(f"look {looks}: {look.reason}; waiting for the rest of the run to finish")
                sleep(IDLE_POLL_SECONDS)
                continue
            log(f"look {looks}: {look.reason}")
            if look.action in ("rescue", "refused"):
                return look.action, look.reason
            if not look.waiting:
                interval = IDLE_POLL_SECONDS
                owned = [job for job in jobs if job_pool(job)]
                # A re-run that runs its own admission (a full one, or a re-run
                # of a failed admission) makes its shards only after that
                # admission, so its watch goes on until the run finishes.
                own_admission = any(job.get("name") == ADMISSION_JOB
                                    and not carried(job, target.attempt_started_at) for job in jobs)
                # Do not stop merely because the currently visible jobs were
                # accepted. A Linux gate or a sibling can create another job
                # later, and its runner hook may refuse it after this point.
                # Stay until the run completes (or the bounded watch expires)
                # so every owned-pool refusal gets a retry.
        if now() >= deadline:
            return "stop", "watch limit reached"
        sleep(interval)


def next_attempt(target: Target) -> str:
    """Where a re-run of failed jobs goes next."""
    following = target.attempt + 1
    if target.path == CMUX_NEXT_WORKFLOW_PATH:
        # The bot's re-run: a free Blacksmith slot, else the owned label (next_macos_cascade.retry_label).
        return f"attempt {following} re-admits through fast checks, a free owned Mac, then Blacksmith macOS"
    if target.side:
        return f"attempt {following} takes the side lane's Blacksmith default"
    if following <= LAST_OWNED_ATTEMPT and not target.e2e:
        return f"attempt {following} goes back to the owned labels, where the sweeper watches it"
    return f"attempt {following} takes retry_runner on Blacksmith"


def pull_moved(api: GitHub, target: Target, sleep: Callable[[float], None],
               log: Callable[[str], None]) -> str:
    """Why the pull request (or main) no longer wants this run, or "" when it still does."""
    if target.nightly:
        # nightly.yml's concurrency group never cancels in progress: a newer
        # run waits behind this one, and a re-run of this one would join the
        # group and cancel that pending run. Leave the revision to it.
        newer = read(lambda: api.newer_unfinished_runs(target.path, target.run_id, target.push_branch or MAIN_BRANCH), sleep, log)
        if newer:
            return f"a newer nightly run on {target.push_branch or MAIN_BRANCH} ({newer[0]}) has not finished and builds instead"
        # nightly-next runs are never pending at the workflow level (a run-scoped
        # group); their builds share one job-level slot instead, where a rerun of
        # this older run would replace the newest push's waiting build.
        if target.push_branch == "nightly-next":
            head = read(lambda: api.branch_head("nightly-next"), sleep, log)
            if head != target.head_sha:
                return "nightly-next has moved on, and the newer push's run builds it"
        return ""
    if target.push_branch:
        # Not the branch head: a head commit outside the workflow's paths has no
        # run, and the newest push run that does cover the branch must finish.
        newer = read(lambda: api.newer_push_runs(target.path, target.run_id, target.push_branch), sleep, log)
        if newer:
            return f"a newer push run on {target.push_branch} ({newer[-1]}) covers the branch instead"
        return ""
    if (target.e2e or target.side) and not target.pr_number:
        return ""  # a dispatch or schedule has no head to move
    if target.main:
        head = read(lambda: api.branch_head(MAIN_BRANCH), sleep, log)
        if head != target.head_sha:
            return (f"{MAIN_BRANCH} has moved on, and ci-main-full-suite.yml dispatches its new HEAD "
                    "once this run completes")
        return ""
    pull = read(lambda: api.pull(target.pr_number), sleep, log)
    if pull.get("state") != "open":
        return "the pull request is closed"
    if (pull.get("head") or {}).get("sha") != target.head_sha:
        return "the pull request has a newer head, whose own run replaces this one"
    return ""


_DELIVERY_CONTROL_JOBS = frozenset({
    "changes", "decide", "runner", "pick-nightly-app-runner", "pick-nightly-build-runner",
    "find-nightly-next-recovery", "resolve-nightly-cmux-tui-client",
    "route-visual-gate-nightly",
})


def started_delivery_work(api: GitHub, target: Target, sleep: Callable[[float], None],
                          log: Callable[[str], None]) -> str:
    """Return started delivery jobs; queued/unassigned jobs remain eligible for capacity rescue."""
    if not is_delivery_target(target):
        return ""
    jobs = read(lambda: api.jobs(target.run_id, target.attempt), sleep, log)
    started: list[str] = []
    for job in jobs:
        name = str(job.get("name") or job.get("id") or "").split("(", 1)[0].strip()
        if name in _DELIVERY_CONTROL_JOBS:
            continue
        status = job.get("status")
        assigned = bool(job.get("runner_name") or job.get("runner_id"))
        if status in {"queued", "waiting", "pending", "requested"} and not assigned:
            continue
        if status == "completed" and not assigned and job.get("conclusion") in {"skipped", "cancelled", "action_required"}:
            continue
        started.append(str(job.get("name") or job.get("id")))
    return ", ".join(sorted(started))


def placement_job_for_rescue(api: GitHub, target: Target, jobs: Sequence[Mapping[str, Any]],
                             sleep: Callable[[float], None], log: Callable[[str], None]) -> int | None:
    """Return the successful placement job to re-run, or None when the head is not proven safe."""
    if (target.path != CMUX_NEXT_WORKFLOW_PATH or not target.pr_number
            or target.attempt >= CMUX_NEXT_LAST_PLACED_ATTEMPT):
        return None
    found = [job for job in jobs if job.get("name") == CMUX_NEXT_PLACEMENT_JOB
             and job.get("id") is not None]
    if len(found) != 1 or found[0].get("status") != "completed" or found[0].get("conclusion") != "success":
        return None
    reader = getattr(api, "workflow_file", None)
    if reader is None:
        return None
    workflow = read(lambda: reader(CMUX_NEXT_WORKFLOW_PATH, target.head_sha), sleep, log)
    if not workflow or "macos-placement:" not in workflow:
        return None
    if target.attempt >= 2 and CMUX_NEXT_ATTEMPT_3_PLACEMENT not in workflow:
        return None
    return int(found[0]["id"])


def rescue(api: GitHub, target: Target, *, now: Callable[[], dt.datetime], sleep: Callable[[float], None],
           log: Callable[[str], None], failed_only: bool = False,
           deadline: dt.datetime | None = None, refused: bool | None = None, refusal: bool = False,
           placement: bool = False) -> str:
    """Retry completed refusals; never cancel an active current-head PR. Returns what happened.

    `failed_only` (a refused job) re-runs only the failed and cancelled jobs,
    keeping what passed, and needs no cancel when the run already finished.
    `refused` (default `failed_only`) is whether a run that already finished
    may be re-run: an E2E run stuck in the queue that then finished was
    likely cancelled by a newer dispatch, which re-running it would cancel.
    `refusal` is whether the fleet refused a job (not merely left it queued).
    """
    # Main's run is re-run after a refusal whether or not main moved: the
    # refusal is the fleet's, and a red run would open main's red-CI issue.
    # A stuck later attempt re-runs its failed jobs too, but is no refusal.
    keep_main = target.main and refusal
    moved = "" if keep_main else pull_moved(api, target, sleep, log)
    if moved and target.push_branch and target.path == CMUX_NEXT_WORKFLOW_PATH:
        # These workflows queue each push Mac job in a group per branch (one
        # runs, one waits, and pushes do not cancel in progress), so a newer
        # push never makes this run cancel. Not re-run either: a re-run would
        # join the branch group and replace the newer run's waiting job.
        return f"not rescued: {moved}; a push run is never cancelled for a newer push"
    if moved and target.side and target.pr_number:
        # A superseded pull-request run may still hold its concurrency slot.
        # Cancel it only when nothing in this attempt has started; killing a
        # sibling that is already producing useful output would waste work.
        run = read(lambda: api.run(target.run_id), sleep, log)
        if not run:
            return f"not rescued: the run could not be read ({moved})"
        if int(run.get("run_attempt") or 0) != target.attempt:
            return "not rescued: someone else already re-ran the run"
        if run.get("status") == "completed":
            return f"not rescued: {moved}"
        jobs = read(lambda: api.jobs(target.run_id, target.attempt), sleep, log)
        if any(job.get("status") == "in_progress" for job in jobs):
            return f"not rescued: {moved}; a sibling already started"
        busy = "" if refusal else started_delivery_work(api, target, sleep, log)
        if busy:
            return f"not rescued: {moved}; started delivery work ({busy}) is never cancelled"
        api.cancel(target.run_id)
        return f"cancelled run {target.run_id}, not re-run: {moved}"
    if moved and (target.main or target.nightly or target.push_branch):
        # Main's stuck run holds its concurrency group, so nothing newer can
        # start until it finishes: cancel it, and its completion dispatches
        # the new HEAD. A superseded push run only holds a slot the newer run needs.
        run = read(lambda: api.run(target.run_id), sleep, log)
        if not run:
            return f"not rescued: the run could not be read ({moved})"
        if int(run.get("run_attempt") or 0) != target.attempt:
            return "not rescued: someone else already re-ran the run"
        if run.get("status") == "completed":
            return f"not rescued: {moved}"
        busy = "" if refusal else started_delivery_work(api, target, sleep, log)
        if busy:
            return f"not rescued: {moved}; started delivery work ({busy}) is never cancelled"
        api.cancel(target.run_id)
        return f"cancelled run {target.run_id}, not re-run: {moved}"
    if moved:
        return f"not rescued: {moved}"
    run = read(lambda: api.run(target.run_id), sleep, log)
    if int(run.get("run_attempt") or 0) != target.attempt:
        return "not rescued: someone else already re-ran the run"
    if run.get("status") != "completed" and deadline is not None and \
            (deadline - now()).total_seconds() < CANCEL_WAIT_SECONDS + RERUN_MARGIN_SECONDS:
        # A job killed between the cancel and the re-run would leave the
        # pull request's run cancelled for good; leave it as GitHub has it.
        return "not rescued: too little of the job left to cancel and re-run"
    if run.get("status") == "completed":
        if not (failed_only if refused is None else refused):
            return "not rescued: the run already finished"
        api.rerun_failed(target.run_id, target.attempt + 1)
        return f"re-ran the failed jobs of run {target.run_id}; {next_attempt(target)}"
    placement_job_id = None
    if placement:
        jobs = read(lambda: api.jobs(target.run_id, target.attempt), sleep, log)
        placement_job_id = placement_job_for_rescue(api, target, jobs, sleep, log)
        if placement_job_id is None:
            return ("not rescued: the current pull-request run has no proven successful placement job at its head")
    if target.pr_number and target.path != IOS_KIT_WORKFLOW_PATH and placement_job_id is None:
        # Actions cannot re-run a queued job while its run is active, and a
        # job-level retry would retain the successful upstream placement.
        # Never cancel an open PR at its current head to obtain a new attempt.
        return ("not rescued: the current pull-request run is active; Actions requires "
                "it to finish before re-running with fresh placement")
    busy = "" if refusal else started_delivery_work(api, target, sleep, log)
    if busy:
        return f"not rescued: started delivery work ({busy}) is never cancelled"
    api.cancel(target.run_id)
    log(f"cancelled run {target.run_id}")
    started = now()
    forced_at: float | None = None
    while True:
        sleep(10)
        run = read(lambda: api.run(target.run_id), sleep, log)
        if int(run.get("run_attempt") or 0) != target.attempt:
            return "not rescued: someone else already re-ran the run"
        if run.get("status") == "completed":
            break
        waited = (now() - started).total_seconds()
        if (forced_at is None and waited >= FORCE_CANCEL_AFTER_SECONDS) or \
                (forced_at is not None and waited - forced_at >= FORCE_CANCEL_AGAIN_SECONDS):
            forced_at = waited
            try:
                api.force_cancel(target.run_id)
                log(f"force-cancelled run {target.run_id} ({round(waited)}s after cancel)")
            except urllib.error.HTTPError as error:
                # Most likely the run settled since the read; the next read
                # sees it. Aborting here would leave it cancelled for good.
                log(f"force-cancel of run {target.run_id} refused ({error.code}); still waiting")
        if waited >= CANCEL_WAIT_SECONDS:
            raise Aborted(f"run {target.run_id} did not finish {CANCEL_WAIT_SECONDS}s after cancel; not re-run")
    # A push during the cancel starts the new head's run; re-running the old
    # head now would join its concurrency group and cancel it.
    moved = "" if keep_main else pull_moved(api, target, sleep, log)
    if moved:
        return f"cancelled but not re-run: {moved}"
    if placement_job_id is not None:
        api.rerun_job(target.run_id, placement_job_id, target.attempt + 1)
        return (f"re-ran placement job {placement_job_id} of run {target.run_id}; "
                "its dependent jobs get fresh owned-pool placement")
    if failed_only:
        api.rerun_failed(target.run_id, target.attempt + 1)
        return f"re-ran the failed jobs of run {target.run_id}; {next_attempt(target)}"
    api.rerun(target.run_id, target.attempt + 1)
    if target.attempt + 1 <= LAST_OWNED_ATTEMPT and not target.e2e and target.path != CMUX_NEXT_WORKFLOW_PATH:
        return (f"re-ran run {target.run_id}; attempt {target.attempt + 1} picks again, the owned machines "
                "free now first, and the sweeper watches it")
    if target.path == CMUX_NEXT_WORKFLOW_PATH:
        return f"re-ran run {target.run_id}; {next_attempt(target)}"
    return f"re-ran run {target.run_id}; attempt {target.attempt + 1} takes an ephemeral pool"


def main(argv: Sequence[str] | None = None, env: Mapping[str, str] | None = None, *,
         api: GitHub | None = None, now: Callable[[], dt.datetime] | None = None,
         sleep: Callable[[float], None] = time.sleep) -> int:
    env = os.environ if env is None else env
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.parse_args(argv)
    clock = now or (lambda: dt.datetime.now(dt.timezone.utc))
    lines: list[str] = []

    def log(text: str) -> None:
        print(text, flush=True)
        lines.append(text)

    def finish(outcome: str) -> int:
        log(outcome)
        if env.get("GITHUB_STEP_SUMMARY"):
            with open(env["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as handle:
                handle.write("### Persistent-pool rescue\n\n" + "\n".join(f"- {line}" for line in lines) + "\n")
        return 0

    if (env.get("POOL_OWNED") or "").strip() != "1":
        return finish("owned pools are off (CI_PR_POOL_OWNED is not 1); nothing to watch")
    seconds = budget(env.get("RESCUE_SECONDS"))
    if seconds is None:
        return finish(f"CI_OWNED_POOL_RESCUE_SECONDS must be {MIN_BUDGET_SECONDS} to {MAX_BUDGET_SECONDS}; "
                      "nothing to watch")
    side_seconds = side_budget(env.get("SIDE_RESCUE_SECONDS"))
    if side_seconds is None:
        return finish(f"SIDE_RESCUE_SECONDS must be {MIN_BUDGET_SECONDS} to {MAX_BUDGET_SECONDS}; "
                      "nothing to watch")
    repository = env.get("GITHUB_REPOSITORY") or ""
    client = api or GitHub(env.get("GH_TOKEN") or env.get("GITHUB_TOKEN") or "", repository,
                           read_token=env.get("READ_TOKEN") or "")
    if (env.get("SWEEP") or "").strip() == "1":
        # One job for every marked run (sweep()); its per-run lines go to the log only.
        outcomes = sweep(client, repository, seconds=seconds, queue_rounds=env.get("QUEUE_ROUNDS"),
                         now=clock, log=lambda text: print(text, flush=True), side_seconds=side_seconds)
        return finish("swept: " + (", ".join(f"{count} {outcome}" for outcome, count in sorted(outcomes.items()))
                                   or "no run needed a watch"))
    run_id = (env.get("WATCH_RUN_ID") or "").strip()
    if run_id:
        # Dispatched by the picker's job: read the run it names and check it
        # exactly as a workflow_run event's run would be.
        if not run_id.isdigit():
            return finish(f"not watched: run id {run_id!r} is not a number")
        try:
            run = read(lambda: client.run(int(run_id)), sleep, log)
            event = {"workflow_run": run}
        except READ_ERRORS as error:
            finish(f"gave up: could not read run {run_id}: {error}")
            return 1
    else:
        with open(env["GITHUB_EVENT_PATH"], encoding="utf-8") as handle:
            event = json.load(handle)
    try:
        event = {**event, "workflow_run": recover_cmux_next_pull(client, event.get("workflow_run") or {}, sleep, log)}
    except READ_ERRORS as error:
        finish(f"could not recover the pull request: {error}")
        return 1
    target = target_from_event(event, repository)
    if isinstance(target, str):
        return finish(f"not watched: {target}")
    if ((env.get("LATE_PLACEMENT") or "").strip() == "1" and target.attempt == 1
            and not (target.e2e or target.main or target.side)):
        target = dataclasses.replace(target, late=True)
    try:
        return finish(follow(client, target, seconds=seconds, queue_rounds=env.get("QUEUE_ROUNDS"),
                             now=clock, sleep=sleep, log=log, side_seconds=side_seconds))
    except (*READ_ERRORS, Aborted) as error:
        # A failed watch leaves the run exactly as GitHub scheduled it.
        finish(f"gave up: {error}")
        return 1


def follow(client: GitHub, target: Target, *, seconds: int, queue_rounds: str | None,
           now: Callable[[], dt.datetime], sleep: Callable[[float], None], log: Callable[[str], None],
           rescue_sleep: Callable[[float], None] | None = None, latest: dt.datetime | None = None,
           light_retry: bool = False, side_seconds: int | None = None) -> str:
    """Watch one run and rescue it when it needs it. Returns the outcome; raises READ_ERRORS or Aborted.

    The sweeper stops a watch by making `sleep` raise; a rescue paces itself
    with `rescue_sleep` (default `sleep`) so a cancel it started is always
    followed by its re-run, and `latest` caps the rescue deadline at the
    sweeper's end plus its grace.
    """
    rescue_sleep = rescue_sleep or sleep
    clock = now
    effective_seconds = side_seconds if target.path == CMUX_NEXT_WORKFLOW_PATH and side_seconds is not None else seconds
    if target.path == IOS_KIT_WORKFLOW_PATH:
        effective_seconds = min(effective_seconds, 180)

    def capped(deadline: dt.datetime) -> dt.datetime:
        return min(deadline, latest) if latest is not None else deadline

    subject = (f"pull request #{target.pr_number}'s {target.path}" if target.pr_number else
               f"a dispatch of {target.path}") \
        if target.e2e else f"main's full-suite dispatch at {target.head_sha[:12]}" if target.main \
        else f"{target.push_branch or MAIN_BRANCH}'s nightly build at {target.head_sha[:12]}" if target.nightly \
        else f"pull request #{target.pr_number}" if target.pr_number else f"a run of {target.path}"
    if target.side and not target.nightly:
        subject += " (side lane)"
    # ci.yml's and test-ios.yml's pickers queue on purpose, within the queue
    # rounds: their owned jobs may wait up to the pool's expected wait (see the docstring).
    queue_extra = queue_seconds(queue_rounds) if target.path in QUEUEING_WORKFLOW_PATHS else 0
    if target.nightly:
        # The trusted minis seed DerivedData on every push to main, as this run
        # starts: let the app build wait one round behind a seed.
        queue_extra = QUEUE_ROUND_SECONDS
    log(f"watching run {target.run_id} of {subject} (budget {effective_seconds + queue_extra}s"
        + (f": {effective_seconds}s past the {queue_extra}s an owned job may expect to wait)" if queue_extra else ")"))
    # A rescue may run past the watch deadline, within the job's own timeout,
    # so a cancel is never started without the time to settle and re-run.
    started = clock()
    deadline = started + dt.timedelta(seconds=target.watch_limit)
    rescue_deadline = capped(deadline + dt.timedelta(seconds=RESCUE_GRACE_SECONDS))
    # Every attempt gets the queue allowance: a re-run's owned jobs queue on the owned labels like attempt 1's.
    first_budget = effective_seconds + queue_extra
    outcome, reason = watch(client, target, budget_seconds=first_budget, now=clock, sleep=sleep,
                            log=log, deadline=deadline, floor_seconds=effective_seconds)
    if outcome not in ("rescue", "refused"):
        return f"stopped: {reason}"
    if outcome == "refused" and target.path == CMUX_NEXT_WORKFLOW_PATH and target.attempt > 1:
        # A cmux-next re-run's next attempt takes the Blacksmith overflow, and a
        # re-run of failed jobs would re-run a real failure with the refusal.
        jobs = read(lambda: client.jobs(target.run_id, target.attempt), sleep, log)
        other = [str(job.get("name")) for job in jobs if job.get("conclusion") in ("failure", "timed_out")
                 and not carried(job, target.attempt_started_at) and not refused(job)]
        if other:
            return (f"not rescued: attempt {target.attempt} also failed for a reason that is not a refusal "
                    f"({', '.join(sorted(other))})")
    log(f"{'rescue' if outcome == 'rescue' else 'refused'}: {reason}")
    while True:
        # From attempt 2 on, keep what passed: only the owned jobs are moved.
        # An E2E run always keeps what passed (see the module docstring). A
        # cmux-next queue alarm on attempt 1 is the exception: its placement
        # job must run again to observe a newly free GUI/session Mac, and
        # rerun-failed-jobs would keep the successful placement output.
        failed_only = (outcome == "refused" or target.attempt > 1 or target.e2e
                       or target.side and target.path != CMUX_NEXT_WORKFLOW_PATH)
        result = rescue(client, target, now=clock, sleep=rescue_sleep, log=log, failed_only=failed_only,
                        deadline=rescue_deadline,
                        refused=(outcome == "refused") if target.e2e or target.side else None,
                        refusal=outcome == "refused",
                        placement=(outcome == "rescue" and target.path == CMUX_NEXT_WORKFLOW_PATH
                                   and bool(target.pr_number) and " queued on " in reason))
        log(result)
        # Only an E2E full re-run picks a new runner in this watch. Other CI
        # re-runs are resumed by the sweeper through owned_reruns().
        if not target.e2e or not result.startswith("re-ran every job") or target.attempt + 1 > LAST_OWNED_ATTEMPT:
            return "done"
        full_rerun = True
        target = dataclasses.replace(target, attempt=target.attempt + 1, full_rerun=full_rerun, late=False)
        deadline = min(clock() + dt.timedelta(seconds=target.watch_limit), started + dt.timedelta(
            seconds=JOB_TIMEOUT_SECONDS - RESCUE_GRACE_SECONDS - JOB_TIMEOUT_MARGIN_SECONDS))
        rescue_deadline = capped(deadline + dt.timedelta(seconds=RESCUE_GRACE_SECONDS))
        outcome, reason = watch(client, target, budget_seconds=effective_seconds, now=clock, sleep=sleep, log=log,
                                deadline=deadline)
        if outcome not in ("rescue", "refused"):
            return f"stopped watching attempt {target.attempt}: {reason}"
        log(f"attempt {target.attempt}: {'rescue' if outcome == 'rescue' else 'refused'}: {reason}")


# The sweeper (SWEEP=1). The pickers of ci.yml, the dispatch workflows and test-ios.yml
# upload an artifact named WATCH_MARKER when they place attempt 1 on an owned
# pool, and ci-macos.yml's late-placement uploads LATE_WATCH_MARKER when it
# moves jobs onto one. Listing each name repository-wide is one request that
# names every such run, finished or not, so one job watches them all: each
# run gets a thread running follow(), the per-run watch.
WATCH_MARKER = "owned-pool-watch"
LATE_WATCH_MARKER = "owned-pool-watch-late"
SWEEP_TICK_SECONDS = 60
# A sweeper adopts runs this long, then stops its watches and gives any rescue
# it started RESCUE_GRACE_SECONDS. ci-owned-pool-rescue.yml's two-hourly cron
# queues the next one in the concurrency group, so it starts as this one
# ends, and one dropped cron still leaves one queued.
SWEEP_SECONDS = 5 * 60 * 60
# Older runs are left alone: their watch would be past its limit. A run that
# finished (a refusal) during a handover is still inside it, so the next
# sweeper re-runs it.
SWEEP_MAX_AGE_SECONDS = E2E_WATCH_LIMIT_SECONDS
# A marker listing page covers this many runs, newest first by artifact id.
# One page held about two hours of owned placements on 2026-09-25 but only one
# on 2026-09-27 (87 an hour), and an artifact's id trails its upload time by
# up to 78 minutes (measured over 400 markers that day): six markers uploaded
# 11:51 to 12:15 took ids among markers an hour older, never reached page
# one, and two of their runs failed unrescued. So the sweeper pages back until
# a page ends MARKER_ORDER_SKEW past SWEEP_MAX_AGE_SECONDS, at most
# SWEEP_LISTING_PAGES.
SWEEP_LISTING = 100
SWEEP_LISTING_PAGES = 5
MARKER_ORDER_SKEW = dt.timedelta(minutes=90)


class Stopping(Aborted):
    pass


# A run that finished this long before a sweeper started is left alone: the
# sweeper before it was running then and has already acted on it.
SWEEP_FINISHED_SECONDS = 30 * 60


def sweep_target(run: Mapping[str, Any], repository: str, *, late: bool, full_rerun: bool = False,
                 since: dt.datetime | None = None) -> Target | str:
    """The target for a marked run, resuming the attempt its rescue re-ran (LAST_OWNED_ATTEMPT at most).

    A finished run is only worth a look when it failed after `since`: a
    refusal nobody re-ran yet. `full_rerun` says the re-run ran the picker
    again (a stuck run's re-run, or a person's full one), so its own markers
    decide, the picker's and then late-placement's.
    """
    attempt = int(run.get("run_attempt") or 0)
    if attempt < 1 or attempt > LAST_OWNED_ATTEMPT and not owned_rerun(run):
        return f"attempt {attempt}"
    if run.get("status") == "completed":
        if run.get("conclusion") != "failure":
            return f"finished ({run.get('conclusion')})"
        finished = parse_time(run.get("updated_at"))
        if since is not None and finished is not None and finished < since:
            return "finished before this sweeper's predecessor stopped"
    target = target_from_event({"workflow_run": {**run, "run_attempt": 1}}, repository)
    if isinstance(target, str):
        return target
    if attempt > 1:
        # A re-run (a rescue, the failure attribution, or a person): follow its owned jobs, if any.
        return dataclasses.replace(target, attempt=attempt, full_rerun=full_rerun,
                                   late=full_rerun and not (target.e2e or target.main or target.side))
    if late and not (target.e2e or target.main or target.side):
        return dataclasses.replace(target, late=True)
    return target


def sweep(client: GitHub, repository: str, *, seconds: int, queue_rounds: str | None,
          now: Callable[[], dt.datetime], log: Callable[[str], None],
          sweep_seconds: int = SWEEP_SECONDS, tick_seconds: float = SWEEP_TICK_SECONDS,
          wait: Callable[[float], None] = time.sleep, light_retry: bool = False,
          side_seconds: int | None = None) -> dict[str, int]:
    """Watch every marked run until `sweep_seconds` pass. Returns outcome counts."""
    stopping = threading.Event()
    lock = threading.Lock()
    outcomes: dict[str, int] = {}
    seen: set[int] = set()
    rerun_seen: set[tuple[int, int]] = set()  # re-runs, once per attempt (owned_reruns())
    threads: list[threading.Thread] = []
    started = now()
    latest = started + dt.timedelta(seconds=sweep_seconds + RESCUE_GRACE_SECONDS)
    since = started - dt.timedelta(seconds=SWEEP_FINISHED_SECONDS)

    def watch_sleep(delay: float) -> None:
        if stopping.wait(delay):
            raise Stopping("the sweeper is handing over")

    def one(target: Target) -> None:
        def say(text: str) -> None:
            log(f"[run {target.run_id}] {text}")
        try:
            outcome = follow(client, target, seconds=seconds, queue_rounds=queue_rounds,
                             now=now, sleep=watch_sleep, log=say, rescue_sleep=wait, latest=latest,
                             light_retry=light_retry, side_seconds=side_seconds)
        except Stopping:
            outcome = "handed over"
        except (*READ_ERRORS, Aborted) as error:
            outcome = "gave up"
            say(f"gave up: {error}")
        except Exception as error:  # noqa: BLE001 - one run's bug must not end every other watch
            outcome = "error"
            say(f"error: {type(error).__name__}: {error}")
        else:
            say(outcome)
        with lock:
            key = outcome.split(":")[0]
            outcomes[key] = outcomes.get(key, 0) + 1

    def adopt(run_id: int, late: bool) -> None:
        seen.add(run_id)
        try:
            run = read(lambda: client.run(run_id), wait, log)
        except READ_ERRORS as error:
            seen.discard(run_id)  # the next tick tries again
            log(f"[run {run_id}] could not read the run ({error})")
            return
        rerun_seen.add((run_id, int(run.get("run_attempt") or 0)))
        full_rerun = False
        if int(run.get("run_attempt") or 0) > 1:
            # A full re-run ran the picker again; a re-run of failed jobs kept attempt 1's.
            try:
                jobs = read(lambda: client.jobs(run_id, int(run["run_attempt"])), wait, log)
            except READ_ERRORS as error:
                seen.discard(run_id)
                log(f"[run {run_id}] could not read attempt {run['run_attempt']} ({error})")
                return
            picker = E2E_PICKER_JOB if run.get("path") in DISPATCH_WORKFLOW_PATHS else PICKER_JOB
            attempt_started = parse_time(run.get("run_started_at") or run.get("created_at"))
            full_rerun = any(job.get("name") == picker and int(job.get("run_attempt") or 0) > 1
                             and not carried(job, attempt_started) for job in jobs)
        try:
            run = recover_cmux_next_pull(client, run, wait, log)
        except READ_ERRORS as error:
            seen.discard(run_id)
            rerun_seen.discard((run_id, int(run.get("run_attempt") or 0)))
            log(f"[run {run_id}] could not recover its pull request ({error}); next tick")
            return
        target = sweep_target(run, repository, late=late, full_rerun=full_rerun, since=since)
        if isinstance(target, str):
            log(f"[run {run_id}] not watched: {target}")
            return
        thread = threading.Thread(target=one, args=(target,), name=f"run-{run_id}", daemon=True)
        thread.start()
        threads.append(thread)

    while (now() - started).total_seconds() < sweep_seconds:
        oldest = now() - dt.timedelta(seconds=SWEEP_MAX_AGE_SECONDS)
        # The picker's marker first: a run with both is watched the ordinary way.
        for name, late in ((WATCH_MARKER, False), (LATE_WATCH_MARKER, True)):
            try:
                marked = client.marked_runs(name, SWEEP_LISTING, oldest, SWEEP_LISTING_PAGES, log=log)
            except READ_ERRORS as error:
                log(f"could not list {name} markers ({error}); next tick")
                continue
            for run_id, created in marked:
                if run_id in seen or (created is not None and created < oldest):
                    continue
                adopt(run_id, late)
        # Side-lane workflows have no picker marker. Their queued/in-progress
        # runs are still adopted directly so a full side label overflows after
        # the same alarm instead of waiting for a failure artifact.
        try:
            for run in getattr(client, "side_runs", lambda *_: [])(oldest, SWEEP_LISTING):
                run_id = int(run.get("id") or 0)
                if run_id and run_id not in seen:
                    adopt(run_id, False)
        except READ_ERRORS as error:
            log(f"could not list unmarked side-lane runs ({error}); next tick")
        # A re-run of failed jobs goes back to the minis with no marker of its own; two listings a tick.
        try:
            reruns = client.owned_reruns(SWEEP_LISTING)
        except READ_ERRORS as error:
            log(f"could not list re-runs ({error}); next tick")
            reruns = []
        for run_id, attempt in reruns:
            if (run_id, attempt) not in rerun_seen:
                adopt(run_id, False)
        threads = [thread for thread in threads if thread.is_alive()]
        log(f"tick: {len(threads)} run(s) watched, {client.remaining or '?'} of "
            f"{client.limit or '?'} API requests left this hour")
        wait(tick_seconds)
    log("handing over: stopping watches; rescues under way finish")
    stopping.set()
    # One grace for all of them: a rescue started before the stop settles
    # within it (CANCEL_WAIT_SECONDS plus the re-run; rescue() checks `latest`).
    end = time.monotonic() + RESCUE_GRACE_SECONDS
    for thread in threads:
        thread.join(max(0.0, end - time.monotonic()))
    return outcomes

if __name__ == "__main__":
    raise SystemExit(main())
