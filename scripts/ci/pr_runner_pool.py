#!/usr/bin/env python3
"""Pick the macOS pool a pull request CI run lands on.

ci.yml's `changes` job calls this once per run, and every pull-request macOS
job in the run reads the answer: compile admission, cli-product-tests after
it, the remote daemon, package and Release build lanes. A run
on a Blacksmith pool is never split across pools, because the compiled product
only loads under the Xcode that linked it (#14163). A run on an owned pool may be, per job (see "Per-job placement"
below).

The run goes where it expects to wait least (pick()):

    vars.CI_PR_POOL_ORDER, comma-separated; by default
      blacksmith-12vcpu-macos-26   same macOS and Xcode as the lane, faster
      blacksmith-6vcpu-macos-26    vars.MACOS_RUNNER_PR today
      blacksmith-6vcpu-macos-15    macOS 15 Xcode (vars.CMUX_CI_XCODE_APP_MACOS_15),
                                   the pool and Xcode main's own CI runs on

    expected wait = that label's queued jobs over its Blacksmith plan capacity,
                    times a job's length there (JOB_MINUTES: 12vcpu jobs run
                    about twice as fast), plus COLD_ROUNDS on the macOS 15
                    pool, which has no DerivedData seed for its Xcode and
                    compiles cold

Owned pools come first in the default order and take the run while the jobs
they would hold start within vars.CI_PR_POOL_QUEUE_ROUNDS job lengths
(default 1, at most MAX_QUEUE_ROUNDS) and within the queue bound
(owned_room()), whatever Blacksmith's expected wait: Blacksmith is overflow.
Comparing with that wait, read from a snapshot up to MAX_SNAPSHOT_MINUTES old,
sent runs off minis busy for a few minutes whenever a Blacksmith pool had
looked free. Otherwise the Blacksmith pool with the least expected wait takes
it, the earlier in the order on a tie.

The wait counts what holds a label now: jobs queued and running, and each
run since the snapshot at what it holds (young_charge(): admission and its
side lanes while it is younger than a job length, its whole peak after, when
the jobs after admission exist). So a run's jobs that do not exist yet hold no
idle mini: a later run takes it, those jobs join the label's queue when they
exist, and GitHub hands out runners in queue order. On 2026-09-25, 31 of 36 owned std
runners sat idle while 21 jobs queued on Blacksmith for 5 to 12 minutes,
because every in-flight run's future jobs held machines at its peak ("-5 of
15 root runners free"). The bound keeps those future jobs from growing the
queue without limit: everything the runs holding a label will need at their
peak (the janitor's `committed`, and the markers of runs since) plus this
run's peak stays within machines x (1 + rounds).

`CI_PR_POOL_QUEUE_ROUNDS == '0'` is the kill switch and restores the old rule
exactly: an owned pool only when the run's peak is free counting every run's
peak (committed and markers), then the first Blacksmith pool with a free
machine (or at most vars.CI_PR_POOL_MAX_QUEUED jobs queued once it arrives),
and when every pool is full the one whose queue is shortest in rounds (a cold
pool counting COLD_ROUNDS more). A pool
holding a queued release or nightly job
is never chosen: pull requests must not delay those. Every Blacksmith pool
is sponsored, so cost is not a reason to prefer one.

`vars.CI_PR_POOL_OVERFLOW == '0'` turns this off. Only the labels in POOLS
are accepted, because each one's Xcode pin is known here.

Owned Macs (fleet RFC, cmuxterm-hq#573) join as class pools keyed by the
label glaeda issues, `glaeda-<class>-xcode-<version>`. glaeda puts that label
only on a dedicated member whose Xcode at the pinned path reports the pinned
build, so the one label carries the class, the availability and the Xcode.
The version follows the pull-request lane's pin (vars.CMUX_CI_XCODE_APP_PR,
`/Applications/Xcode_26.6.app` -> `glaeda-std-xcode-26.6`), so moving the
pin moves the pool, and no runner carries the new label until glaeda has
verified the new Xcode on it. Owned pools are persistent: the machine
outlives the job. They take part only when `vars.CI_PR_POOL_OWNED == '1'`,
and then go first in the default order so Blacksmith is overflow. Their
capacity is the number of machines the fleet manifest gives each label,
published as vars.CI_OWNED_POOL_SLOTS (JSON, `{"glaeda-std-xcode-26.6": 12}`;
`{"std": 12}` and a bare `12` mean the same for the lane's Xcode pin).
The janitor's snapshot counts the jobs queued and running on each owned label
from the job listings it already makes, and `committed`: what the runs
holding the pool need at their peak, read from the marker each one uploads
(`macos-pool-persistent-<run>-<attempt>-<jobs>-<pool>`). No token beyond
GITHUB_TOKEN is needed. A run replayed since the snapshot (its pick not
known yet) counts REPLAYED_RUN_JOBS on the owned pool it could take and one
on its root runners. With the rounds at 0 every run counts its whole peak
against the machines, as before (owned_free()). An owned pool is
skipped when it has no slot count, and like every pool when the snapshot is
older than MAX_SNAPSHOT_MINUTES. With the org route App's token, the runners
API (this repository's and the org's glaeda-minis group, GitHub.runners())
gives the online runners carrying each label, its capacity, and the
idle ones among them; every other online runner counts as busy
(live_pools()); a label with no idle runner is charged the
snapshot's queue, less what its machines finished since, and one job per run
since it, since the API shows no queue.
Read live, in-flight runs' peaks (`committed`, the markers' peaks beyond the
live window) are not charged at all: those are the fallback without the
runners API. With the runners read, attempt 1 does not need the snapshot
either: when it cannot be downloaded or is stale, the owned pools are
decided from the runners alone and Blacksmith's queues count as unknown
(empty): a run that no owned pool takes keeps every job's default, as
before. Read live, the queue bound counts the peaks of the runs of the last
DEFAULT_JOB_MINUTES that took the pool (their later jobs are on the way).
A job on an owned pool may therefore wait up to about CI_PR_POOL_QUEUE_ROUNDS
job lengths, and ci-owned-pool-rescue.yml gives a CI run's jobs that much
(QUEUE_ROUND_SECONDS per round) on top of its budget before it moves the
run to Blacksmith (owned_pool_rescue.py). Without the runners API an
offline machine still counts toward capacity; what that gets wrong,
ci-owned-pool-rescue.yml catches: a run whose
job waits on an owned pool past its budget is re-run on Blacksmith. A re-run
of failed jobs reuses this run's outputs, so a persistent choice also names
`retry_runner`, the Blacksmith pool every macOS job of such a re-run takes
from attempt 3 on (LAST_OWNED_ATTEMPT). The owned order is `std` (48 GB minis),
then `light` (16 GB), then the Blacksmith pools: one order for every job type.

Per-job placement (`vars.CI_PR_POOL_OWNED_SPLIT == '1'`): without it, a run
takes an owned pool only when its whole peak fits, so a full suite on a few
idle minis with the rest busy went to Blacksmith entirely and queued there. With it,
when no owned pool fits the whole run, the run takes the owned pool with the
most room (at least one job), and `owned_jobs` names the jobs that fit,
in priority order (priority()): compile admission first (the heavy compile,
and a mini keeps its warm DerivedData), then the light jobs
(cli-product-tests, the Release build, the remote daemon lane, and
swift-package-tests when it builds no Release helper; see run_plan()).
Each job counts one machine; the jobs after admission reuse its machine.
Every other job of attempt 1 takes
`retry_runner`, the Blacksmith pool on the lane's Xcode.
cli-product-tests then runs compile admission's product on another pool, which
is sound only because both run the same Xcode: the owned label names the
lane's pin, and on 2026-09-24 the minis and Blacksmith's 6vcpu and 12vcpu
macOS 26 images all reported Xcode 26.6 build 17F113. The product only ever
moves from a mini to Blacksmith (admission is always placed first), and
app_host_test_products.check_xcode refuses a product linked by a newer Xcode
than the consumer's, so a drift fails closed instead of crashing in dlopen.
With the split off, a run takes an owned pool only when all its
owned-eligible jobs fit.

Root jobs: compile admission and cli-product-tests (and any job glaeda does
not know) each hold one of a
mini's canonical roots. A class has `canonicalRoots` of them per mini (two on
a std mini, root-1 and root-2), and a compile takes any free root. The first
`canonicalRoots` runners of each mini are its root runners and carry
`glaeda-root-<class>-xcode-<version>` (root_label()); the others are its side
runners. GitHub hands a pool-label job to any free runner, so a root job on
the pool label could land on a mini whose roots were all taken and cost a
rescue re-run; on the root label it waits for a free root runner instead.
Two compiles can still share one mini's roots (see "Spread-first admission"
below). CI_OWNED_POOL_SLOTS gives the root runners' count beside the pool's
(`{"std": 40, "root-std": 20}`). A pool with
a root count sends its placed root jobs (ROOT_JOBS) to the `root_runner`
output, and place() puts no more of them there than its root runners have
room for, by the same expected wait; a
pool without one keeps the pool label for every job. A root job also holds
one of the pool's machines, so it counts against both.

Side lanes (the remote daemon and package lanes, light jobs
that never touch a canonical root) take the pool's side label,
`glaeda-side-<class>-xcode-<version>` (side_label()), the other runners of
each mini, whenever the pool has a root count and more machines than root
runners (the `side_runner` output). On the pool label a side lane landed on a
root runner about half the time (11 of 21 on 2026-09-25, 06:30 to 09:00Z,
3,300 s of root-runner time) and kept a compile or product consumer off that
mini's root while it ran; on cmux7s and cmux9s, with one root, it blocked the
mini's only compile. A pool without a root count keeps the pool label.
The light pool's side runners come first (light_side_lanes()): on attempt 1
of a same-repository pull request whose pick is an owned pool, as many side
lanes as the light side runners idle now take the light side label (the
`light_side_runner` and `light_side_jobs` outputs), and the picked pool
places the rest beside admission and what follows it. The light minis sat
almost idle (about 1% of their runner time over the 7 days to 2026-09-27)
while side lanes held std side runners, because a run takes one owned pool
and std, first in the order with the most room, always won. Placing the
lanes all or nothing kept them off light whenever one of its two side
runners was busy or offline, and most runs have two side lanes.

Warm affinity: an owned Mac keeps compile admission's DerivedData
(owned_build_state.py), and the queue janitor's snapshot carries `warm`: for
each root runner, the main commits its kept build starts from cheaply
(owned_warm_state.py, from the `owned-warm-keys` artifact admission uploads).
When `vars.CI_OWNED_WARM == '1'`, admission is placed on a pool with a root
count and the runners were read live, the picker routes by cost
(warm_distance.picker_route()): each online runner of that root label that
carries its own static label, `glaeda-runner-<runner name>`
(glaeda-cmux-runner gives every root runner one at install), costs its
expected wait (0 when idle, else what its current job has left, from the
snapshot's `running`) plus the compile predicted for its start: a kept build
of this run's merge base (MERGED_ONTO, the merge commit's first parent), of
this pull request (`pr-<PR_NUMBER>`, a re-push), or neither, by the pull
request's own distance tier (scripts/ci/warm-distance-model.json). The root
label costs the cold compile, plus a wait when every online root runner is
busy. When a warm runner is cheapest by ROUTE_MARGIN_SECONDS it
writes `admission_runner`, the JSON array `["<root label>",
"glaeda-runner-<name>"]`, which admission's attempt 1 takes as its runs-on;
a busy one only within the wait CI_PR_POOL_QUEUE_ROUNDS lets the rescue
allow. Otherwise it is empty and admission takes the root label. Nothing
writes a runner label at job time, so the routing App needs only
"Self-hosted runners: Read-only". A warm runner taken between the pick and
the queue leaves admission waiting on its label, and
ci-owned-pool-rescue.yml moves it to Blacksmith.

Distance routing (`vars.CI_OWNED_WARM_DISTANCE`, on unless '0'): the exact
keys above miss most warm starts (on 2026-09-26/27 a near kept build sat on
another, free mini for about a quarter of admissions). With it on, each
admission artifact also carries its mini's root stamps (`roots`:
merged_onto, pr and the pull request's own app Swift files), the builds kept
since the snapshot are folded in live (owned_warm_state.live_warm(), at most
1 + 2 * LIVE_MAX_NEW requests), and warm_distance.picker_distance_route()
scores every free root on every mini with glaeda's hook's near/far/rebuild
tiers (main's diff from each kept merge base, from one blobless shallow
fetch, plus the kept and this pull request's own files). The root label
costs the mean of the idle root runners' costs (where GitHub would put it);
the cheapest runner is pinned when it beats that by ROUTE_MARGIN_SECONDS,
ties broken by cost, then the less loaded mini, then the name. The
`admission_route` output carries the candidates, the pick and its predicted
seconds (warm_distance.route_record()), which admission records.

Spread-first admission (`vars.CI_OWNED_SPREAD == '1'`, off by default): a
std mini has two root runners and a compile takes either free root, so two
compiles (8 to 10 of the mini's 14 cores each) can share a mini while another
mini's root runners sit idle. This picker only names the warm runners, by
tier (`admission_warm`, warm_tiers(): the merge base's, then the pull
request's); ci-macos.yml's admission-placement job, which admission waits
for, re-reads the runners just before admission queues and pins it to an
idle root runner on a mini none of whose root runners is busy
(spread_admission_runner(), admission_placement.py), preferring a warm mini.
With no such mini it takes an idle warm runner, then the root label. Picking
there instead of here keeps other runs' late placement from taking the pinned
runner between the pick and the queue.

GUI token: on a pool with a root count whose gui label
(`glaeda-gui-<class>-xcode-<version>`, one runner per mini) has a count in
CI_OWNED_POOL_SLOTS, the placed gui-token jobs (gui_token_job(): cli-product)
take the `gui_runner` output instead of the root label (gui_runner()), so each
mini gets at most the one such job its gui token allows. A run's owned peak
(`jobs`, and the marker's) counts only the jobs that may take the pool.

The queue comes from the queue janitor, which lists every in-flight run's
jobs each sweep and publishes what it saw as the `macos-pool-load` artifact.
Only a copy uploaded by a run on main of this repository counts, so no other
branch can steer the choice. The janitor sweeps every 10 to 30 minutes, so
every pull request run created since the snapshot is replayed through the
same rule first, one job each, filling a pool's idle slots (its capacity
less what is running) before they count as queued, so a burst of pushes
spreads across the pools instead of all taking the one that looked idle. That costs three
API requests (the artifact listing, its download redirect, and one page of
CI runs); listing jobs here would cost one per in-flight run on every push,
out of the GITHUB_TOKEN's shared budget of about 1000 an hour. A snapshot
older than MAX_SNAPSHOT_MINUTES counts as unknown.

A pull request from a fork into manaflow-ai/cmux gets no repository
variables. It follows the settings and lane the janitor copied into the
snapshot (so the kill switch reaches it too), never pins an Xcode (each job
selects the newest SDK 26 Xcode on the pool it lands on, and the product
consumers restate compile admission's empty pin), and only lands on
ephemeral Blacksmith pools.

Re-runs (LAST_OWNED_ATTEMPT below): attempt 2 is placed like attempt 1,
whoever started it, and a person's re-run of a pull request on any attempt.
A full re-run picks here again without queueing (rounds 0): the owned pools
only for the jobs that fit on machines free now, Blacksmith for the rest. A
re-run of failed jobs keeps this attempt's outputs and its owned jobs take the
owned labels again. github-actions[bot]'s attempt 2 follows a host fault on
one mini (a refusal, a stuck queue, a machine failure), not on the fleet:
until 2026-09-28 it took Blacksmith, where from 09-27 to 09-28 its macOS jobs
queued a p50 of 9 and a p90 of 61 minutes while the minis ran about half
busy. The rescue watches attempt 2 like attempt 1, and its re-run of a job
stuck or refused there is the bot's attempt 3, which takes Blacksmith.
The `persistent` output tells ci.yml to publish the marker the rescue
watcher looks for.

Main's full suite: ci-main-full-suite.yml dispatches ci.yml on main about
32 times a day, each a full suite (compile admission, cli-product-tests and
the side lanes). That is main's own code, so it may
take an owned pool like a same-repository pull request, and ci-macos.yml
already routes a `workflow_dispatch` on `refs/heads/main` through the same
inputs. It is placed like a pull request, split and queue rounds
(CI_PR_POOL_QUEUE_ROUNDS) included, on the owned pools only. With the
split and queue rounds, an owned pool with machines and root runners for
its whole run holds all of it (queued there), not just the jobs that fit:
the rest would take retry_runner and wait behind every overflowed pull
request. A smaller pool (light) still splits, since the excess would wait
past the owned-pool rescue's budget. With no owned pool it keeps its own route
(MACOS_RUNNER_PR), since only an owned pool is a candidate for it. With no Blacksmith pool to compare against, its jobs may
wait up to the queue rounds and the bound (owned_room()). Its side lanes (the
remote daemon and the universal Release build) are in its plan like a pull request's, and read the
pick through the same inputs. Main's CI concurrency group holds one run at a time, so main holds at most
one run's machines. ci-owned-pool-rescue.yml watches it like a pull request.

Anything uncertain keeps today's route: an event other than pull_request or
main's dispatch, a
lane (MACOS_RUNNER_PR) naming another pool or unset (the documented way back
to the macOS 15 lane), an API error, a missing, stale or malformed snapshot,
or an invalid setting. The script then prints an empty runner, and every
job's own expression resolves exactly as before.
"""
from __future__ import annotations
import os as _jd_os, sys as _jd_sys  # noqa: E402
_jd_sys.path.append(_jd_os.path.join(_jd_os.path.dirname(_jd_os.path.abspath(__file__))))
try:  # JOB_END_EPOCH: no rate-limit wait sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # a sparse or one-file checkout without the sibling: the same check, inline
    class job_deadline:  # noqa: N801
        _real = __import__("time").sleep

        @staticmethod
        def sleep(want, what="a GitHub API call", *, reset_at=None, sleep=None, **_kw):
            import time as t
            fn = sleep or t.sleep
            end = int(float(_jd_os.environ.get("JOB_END_EPOCH") or 0))
            if fn is job_deadline._real and end and t.time() + want > end - 90:
                until = t.strftime("%H:%MZ", t.gmtime(reset_at or t.time() + want))
                print(f"::error title=GitHub rate limit::{what}: rate-limited until {until}; not waiting {int(want)}s: "
                      f"the job ends first (JOB_END_EPOCH). Rerun after {until}.", flush=True)
                raise SystemExit(1)
            fn(want)

import argparse
import base64
import concurrent.futures
import gzip
import dataclasses
import datetime as dt
import hashlib
import io
import json
import math
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
import zlib
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import github_spend  # noqa: E402 - per-token request counts, reported when the step exits
import deadline_http  # noqa: E402 - every GitHub call ends by its bound, nothing sent past it
from collections.abc import Callable, Collection, Mapping, Sequence
from typing import Any

_ORIG_DEADLINE_REQUEST = deadline_http.request
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=8)

DEFAULT_RUNNER = "blacksmith-6vcpu-macos-26"
LARGE_RUNNER = "blacksmith-12vcpu-macos-26"
MACOS_15_RUNNER = "blacksmith-6vcpu-macos-15"
# Pool -> the variable holding its Xcode pin; "" keeps the pull-request lane's
# own pin, which is right for every macOS 26 pool.
POOLS = {
    LARGE_RUNNER: "",
    DEFAULT_RUNNER: "",
    MACOS_15_RUNNER: "CMUX_CI_XCODE_APP_MACOS_15",
}
DEFAULT_ORDER = (LARGE_RUNNER, DEFAULT_RUNNER, MACOS_15_RUNNER)
# Owned classes in preference order, ahead of Blacksmith in the default order
# once CI_PR_POOL_OWNED is 1. The order is also widest first: a job sized for a
# class runs on every class before it (std's 48 GB minis run what light's 16 GB
# minis run, never the reverse), which side_lane_placement.compatible_labels()
# reads to spill a starved pool onto an idle wider one. Their label embeds the lane's Xcode version, and
# their POOLS pin is "" (the lane's own), which is the Xcode that label names.
RUN_CLASSES = ("std", "light")
# `glaeda-root-...` are each mini's root runners, the `canonicalRoots` runners
# (two on a std mini) that may take a root job (ROOT_JOBS).
# `glaeda-side-...` are its side runners, the other runners: the light side-lane workflows take it
# (vars.CI_SIDE_LANE_RUNNER, owned_pool_rescue.SIDE_WORKFLOW_PATHS), and so do
# this picker's side lanes (side_runner()). Its jobs hold its pool's machines.
XCODE_VERSION = r"[0-9]+(?:\.[0-9]+)*"
# Optional namespaces keep explicitly configured fleets (such as AWS) out of
# the ordinary mini family while retaining the role labels' semantics.
# `glaeda-session-...` (glaeda#1530) is carried by each mini's console gui runner and by its extra
# session runners: jobs that need a logged-in session but not the console gui token (session_label()).
LEGACY_OWNED_LABEL = re.compile(rf"glaeda-(?:aws-)?(?:root-|side-|gui-|session-|fast-)?(?:xl|std|light)-xcode-{XCODE_VERSION}")
# The plain pool names (RFD 0185): no Xcode version, no glaeda prefix. `mac-std` and `mac-light` are the
# pool and, because side runners carry them too, the side lanes' label; `mac-root-<class>` is a mini's
# root runners; `mac-gui-<class>` and `mac-session-<class>` parse for completeness (the gui lanes ask
# `mac-gui`, MAC_GUI).
PLAIN_OWNED_LABEL = re.compile(r"mac-(?:root-|gui-|session-)?(?:xl|std|light)")
OWNED_LABEL = re.compile(f"(?:{LEGACY_OWNED_LABEL.pattern})|(?:{PLAIN_OWNED_LABEL.pattern})")
# The legacy pool names the plain ones replace, read as aliases only (plain_pool_label()).
LEGACY_TO_PLAIN = re.compile(rf"glaeda-(?:root-|side-|gui-|session-)?(?P<class>xl|std|light)-xcode-(?P<version>{XCODE_VERSION})")
ROOT_PREFIX = "glaeda-root-"
SIDE_PREFIX = "glaeda-side-"
GUI_PREFIX = "glaeda-gui-"
# Unified office GUI label (RFD 0185, cmux#78845): glaeda-gui-{std,light}-xcode-* and glaeda-session-* fold into it.
MAC_GUI = "mac-gui"
SESSION_PREFIX = "glaeda-session-"
ROLE_NAMES = ("root", "side", "gui", "session")
# Capability labels glaeda puts on some runners of an owned pool, requested
# beside the pool label, never alone. `glaeda-ios-sim`: a mini with an iOS
# simulator role and an iOS 26.x runtime (ios_runner_pool.py). They are not
# pools: slots() leaves them out, and capability_slots() reads their count
# (machines, one simulator job each) from CI_OWNED_POOL_SLOTS.
CAPABILITY_LABELS = ("mac-ios-sim", "glaeda-ios-sim")
# glaeda's sim-first runner (teamleaderleo/glaeda#1983): one per simulator
# mini, labelled `glaeda-sim-xcode-<version>` (its Xcode, as the pool label
# names it) without the pool label or `glaeda-ios-sim`. glaeda keeps it online
# while that mini's one simulator token is free, even when the mini's capacity
# units are full and every `glaeda-ios-sim` runner has stopped listening, so an
# online idle one is a free simulator. A job on it holds that simulator, as a
# simulator job on `glaeda-ios-sim` does (SIM_FIRST_CAPABILITY), and may wait
# on the mini for CPU units. Requested alone, not beside a pool label:
# ios_runner_pool.py puts simulator jobs on it, the rescue watches a job queued
# there like one on an owned pool (owned_pool_rescue.job_pool()), and the
# janitor counts it toward `glaeda-ios-sim` (queue_janitor.capabilities()).
SIM_FIRST_LABEL = re.compile(rf"glaeda-sim-xcode-{XCODE_VERSION}")
SIM_FIRST_CAPABILITY = "glaeda-ios-sim"
# A warm key (owned_warm_state.py): a main commit's first 12 hex digits, or
# `pr-<number>` for a kept build of that pull request.
WARM_KEY = re.compile(r"[0-9a-f]{12}|pr-[1-9][0-9]{0,8}")
# `glaeda-runner-<runner name>`: the static label naming one root runner
# (glaeda-cmux-runner runner_label()), which warm affinity puts in runs-on.
RUNNER_LABEL_PREFIX = "glaeda-runner-"
# A glaeda runner's name: `<member>-glaeda` or `<member>-glaeda-<K>`, where
# the member is the mini it runs on (runner_member()).
GLAEDA_RUNNER_NAME = re.compile(r"(?P<member>.+)-glaeda(?:-[0-9]+)?")
XCODE_APP = re.compile(r"/Xcode_([0-9]+(?:\.[0-9]+)*)\.app/?")
PR_XCODE_VARIABLE = "CMUX_CI_XCODE_APP_PR"
OWNED_VARIABLE = "CI_PR_POOL_OWNED"
SPLIT_VARIABLE = "CI_PR_POOL_OWNED_SPLIT"
SLOTS_VARIABLE = "CI_OWNED_POOL_SLOTS"
LIGHT_CLASS = "light"
# The rescue bot (RESCUE_ACTORS) re-runs a run only after a host fault on a mini: the rescue after a refusal or a
# stuck queue (owned_pool_rescue.py), the failure attribution when every failed job is a machine failure
# (classify_failures.py). Its attempt 2 still goes to the owned pool first, like attempt 1: a runner that
# lost communication is offline, and a busy mini's gui runner stops listening, so the label hands the job
# to another mini; a pinned runner (admission's) is never reused across attempts (ci-macos.yml). Its later
# attempts are the rescue moving a job that was stuck or refused on attempt 2, and every runs-on sends
# them to retry_runner (Blacksmith), which ends the loop. Anyone else's re-run follows a code or test
# failure and goes back to the owned pool on any attempt.
RESCUE_ACTOR = "github-actions[bot]"
# Its re-runs come from either identity: GITHUB_TOKEN's, or the cmux-bot App's token the rescue now re-runs
# with. A cmux-bot re-run counted as a person's went back to the owned label on every attempt and looped.
RESCUE_ACTORS = frozenset({RESCUE_ACTOR, "cmux-bot[bot]"})
# The last attempt of the bot's re-runs that may take an owned pool (owned_pool_rescue.LAST_OWNED_ATTEMPT).
LAST_OWNED_ATTEMPT = 2


def host_fault_retry(run_attempt: int, triggering_actor: str | None) -> bool:
    """The bot's re-run past LAST_OWNED_ATTEMPT (see RESCUE_ACTORS): it goes to Blacksmith."""
    return run_attempt > LAST_OWNED_ATTEMPT and (triggering_actor or "").strip() in RESCUE_ACTORS
MAIN_RESERVE_VARIABLE = "CI_OWNED_MAIN_RESERVE"
# Machines and root runners main's full suite leaves free for pull requests.
# 0: main takes the minis like a pull request. A reserve lets it in only
# whole, when the fleet has that many machines free beyond its peak.
DEFAULT_MAIN_RESERVE = 0
# The ref of main's full-suite dispatch (ci-main-full-suite.yml).
MAIN_REF = "refs/heads/main"
MAIN_BRANCH = "main"
# A pull request run holds several macOS machines at once, each job on its
# own. Beside compile admission run the remote daemon and package lanes;
# once admission passes, a full suite adds cli-product-tests (the shell
# regressions) on admission's machine. A run takes an owned pool when
# its own peak (run_jobs) fits there by the expected wait and the queue bound
# (owned_room()); a run whose peak is unknown needs MAX_RUN_JOBS. A run
# created since the snapshot is looked up first (pull_request_routes_since):
# its marker gives the owned pool and peak it took, and a finished `changes`
# job without one means it took none. Its peak counts toward the queue bound,
# and toward the wait only once it is older than a job (young_charge()).
# Only a run still picking is replayed and charged REPLAYED_RUN_JOBS, the
# peak of a compile-only run with the remote daemon lane.
# swift-package-tests (SWIFT_PACKAGE_JOB) is a second side lane on a run that
# builds no Release helper (package_lane_owned()): a package change, or a full
# suite with release_build false, which then peaks at both side lanes
# beside admission and cli-product-tests. MAX_RUN_JOBS counts both;
# the replay charge leaves out the package lane, which a compile-only run
# carries only on a package change. release-build (RELEASE_BUILD_JOB) is the
# package lane's alternative: it runs only on a full suite with release_build,
# exactly when swift-package-tests builds the SDK 15 helper on Blacksmith, so a
# run still has at most two side lanes.
SIDE_LANES = 2
# The side lanes, plus admission and cli-product-tests, which reuses its machine.
MAX_RUN_JOBS = SIDE_LANES + 1
# The jobs such a run places, one more than its machines: cli-product-tests counts on its own.
MAX_PLACED_JOBS = MAX_RUN_JOBS + 1
REPLAYED_RUN_JOBS = 2
# Owned pools once had a stricter snapshot age (20 minutes) than the rest,
# but GitHub delays scheduled runs: the janitor's */10 cron fired 55 minutes
# apart (23:59Z to 00:54Z, 2026-09-25) and every run skipped 40 idle minis.
# They now share MAX_SNAPSHOT_MINUTES; ci-queue-janitor.yml also sweeps when CI
# is requested, and a mini that turns out busy is caught by the rescue.
# With live owned capacity (live_owned_free), runs this recent are subtracted
# from the idle runners: their owned jobs may not have reached a runner yet.
# Older runs' owned jobs are already running, so the runners API shows them busy.
LIVE_WINDOW_MINUTES = 3
# Pools whose machines are discarded after each job; the only ones a fork run may use.
EPHEMERAL_PREFIX = "blacksmith-"

OVERFLOW_VARIABLE = "CI_PR_POOL_OVERFLOW"
ORDER_VARIABLE = "CI_PR_POOL_ORDER"
MAX_QUEUED_VARIABLE = "CI_PR_POOL_MAX_QUEUED"
# An absolute queue limit beside the rounds below; the larger one counts.
DEFAULT_MAX_QUEUED = 0
# Rounds of queue a pool may hold once this run arrives, each as many jobs as
# the pool has machines (see the module docstring). 0 rolls a full pool over
# at once, and takes an owned pool only when the run's peak is free.
QUEUE_ROUNDS_VARIABLE = "CI_PR_POOL_QUEUE_ROUNDS"
DEFAULT_QUEUE_ROUNDS = 1
# More is clamped to this: each round adds 900 s to the rescue's budget
# (owned_pool_rescue.QUEUE_ROUND_SECONDS), which must stay well inside its
# 60-minute watch so a stuck job is still moved.
MAX_QUEUE_ROUNDS = 3
# One round of queue on an owned pool as the rescue counts it (owned_pool_rescue.QUEUE_ROUND_SECONDS):
# a queued owned job is moved to Blacksmith after about this much wait per round, so no job is put
# on an owned queue it would not leave within its rounds.
QUEUE_ROUND_MINUTES = 15
# A pool on another Xcode than the lane's pin (the macOS 15 pool, 26.3) has no
# DerivedData seed: seed-derived-data.yml seeds the lane's Xcode only. Its
# compile admission runs cold, 10 to 20 minutes longer than a seeded one
# (1,034 s and 1,537 s against a 321 s median on 2026-09-24), about one more
# job's length. When every pool is full it counts one more round of queue.
# A free machine there still beats queueing on a full macOS 26 pool: on
# 2026-09-24 the 6vcpu macOS 26 pool queued 45 jobs and 12vcpu 18 while
# macOS 15 ran 1 to 5 of its 10.
COLD_ROUNDS = 1
# Blacksmith concurrency is per label under the manaflow-ai plan. Keep this
# table as the single source for every picker that estimates Blacksmith wait.
BLACKSMITH_CAPACITIES = {
    "blacksmith-12vcpu-macos-26": 5,
    "blacksmith-6vcpu-macos-26": 10,
    "blacksmith-6vcpu-macos-15": 10,
}
POOL_CAPACITY = 10

ARTIFACT_NAME = "macos-pool-load"
SNAPSHOT_FILE = "macos-pool-load.json"
SNAPSHOT_BRANCH = "main"
CI_WORKFLOW = "ci.yml"
MAX_SNAPSHOT_MINUTES = 45
PAGE_SIZE = 100
# A live runner listing (GitHub.runner_pages, read only while the CI_RUNNER_STATE census is stale) pages until the
# listing's total_count, up to this many pages. GitHub lists registrations oldest first, and the old stop at 5 pages
# (500) read none of the online runners of the ~3,700 cmux-fleet-linux registrations (cmux#62792, run 46049698131):
# every reader then saw "no online fleet runner" and took Blacksmith. 50 pages is 5,000 registrations, the
# simple_pool_picker org fallback's bound; the request cost is total_count / 100 and stays inside the caller's
# deadline and _keep_reserve. The repository variable/env CI_RUNNER_LIST_MAX_PAGES=5 restores the old stop.
RUNNER_LIST_MAX_PAGES = 50
RUNNER_LIST_PAGES_VARIABLE = "CI_RUNNER_LIST_MAX_PAGES"


def runner_list_max_pages(env: Mapping[str, str] | None = None) -> int:
    """The page bound of a live runner listing: CI_RUNNER_LIST_MAX_PAGES when a positive whole number, else 50."""
    raw = str((os.environ if env is None else env).get(RUNNER_LIST_PAGES_VARIABLE) or "").strip()
    return int(raw) if raw.isdigit() and int(raw) > 0 else RUNNER_LIST_MAX_PAGES
# The marker ci.yml's changes job uploads when it puts a run on an owned pool.
# Its name is ...-<jobs>p<placed>-<pool> (queue_janitor.py reads <placed>); the
# E2E and iOS markers, and older ones, omit p<placed>.
OWNED_MARKER = re.compile(r"macos-pool-persistent-(?P<run>[0-9]+)-(?P<attempt>[0-9]+)-(?P<jobs>[0-9]+)"
                          r"(?:p(?P<placed>[0-9]+))?-(?P<pool>.+)")
# The job that runs this picker; once it finishes, a run without a marker is off the owned pools.
ROUTING_JOB = "changes"
# The changes job step that is skipped exactly when the pick was not an owned pool.
MARKER_STEP = "Mark a run on a persistent macOS pool"
# Newer runs looked up one by one (two requests at most each); any past this
# many are replayed as unknown.
ROUTE_LOOKUPS = 8
API = "https://api.github.com"
# A refused read is logged with its detail. It is retried once after its Retry-After only when
# the caller opts in with retry_cap > 0, the most it can wait: callers here run under step
# timeouts and budgets (`timeout 120`, a 2-minute placement step, the picker's rounds) that an
# unbounded wait would break, so the default (0) logs and raises after one attempt, as before.

# What a refused GitHub read said: its status, the rate-limit headers and the start of its
# body ("secondary rate limit", "Resource not accessible by integration", ...). urllib's own
# message is only "HTTP Error 403: Forbidden", which cannot tell those apart.
REFUSAL_HEADERS = ("Retry-After", "X-RateLimit-Remaining", "X-RateLimit-Resource")


def refusal(error: "urllib.error.HTTPError") -> str:
    headers = error.headers or {}
    shown = " ".join(f"{name}={headers.get(name)}" for name in REFUSAL_HEADERS if headers.get(name) is not None)
    try:
        body = " ".join(error.read(2000).decode("utf-8", "replace").split())[:300]
    except Exception:  # noqa: BLE001 - the detail is best effort
        body = ""
    return f"HTTP {error.code}" + (f" {shown}" if shown else "") + (f" body: {body}" if body else "")


def retry_wait(error: "urllib.error.HTTPError", cap: float) -> float | None:
    """Seconds to wait before the one retry: a 403 or 429 that carries Retry-After, capped."""
    if error.code not in (403, 429):
        return None
    try:
        after = float((error.headers or {}).get("Retry-After") or "")
    except ValueError:
        return None
    return max(0.0, min(after, cap))


# Requests a live runner read leaves in its token's hour. The routing App (manaflow-glaeda-route) is also the
# runner census publisher's token (cmuxterm-hq runner-state-publish.yml, at most about 15 reads a refresh, one
# refresh every 4 minutes). While the census (CI_RUNNER_STATE) is stale every placement reads runners live; on
# 2026-11-20/21 those reads spent the App's hour within minutes of each reset, so the publisher could never refresh
# and the census stayed stale for 20 h. Stopping here keeps the publisher's share, and its next refresh ends the
# live reads (tests/test_ci_route_quota_reserve.py).
ROUTE_QUOTA_RESERVE = 1000


class RateLimited(RuntimeError):
    """A runner read was refused because the token's GitHub quota is spent.

    It stays a RuntimeError so callers that already fall back on a failed
    census keep doing so; a caller that polls can tell that waiting a few
    seconds and asking again will only be refused again.
    """


def rate_limited(error: BaseException | None) -> bool:
    """True when this error, or one it was raised from, is GitHub's quota refusal.

    That is a 429, or a 403 whose X-RateLimit-Remaining is 0 or that carries
    Retry-After (a secondary limit). A 403 without those headers is a missing
    permission, which this does not claim.
    """
    seen = 0
    while error is not None and seen < 8:
        if isinstance(error, RateLimited):
            return True
        if isinstance(error, urllib.error.HTTPError):
            headers = error.headers or {}
            if error.code == 429 or (error.code == 403 and (
                    str(headers.get("X-RateLimit-Remaining") or "").strip() == "0"
                    or headers.get("Retry-After") is not None)):
                return True
        error = error.__cause__ or error.__context__
        seen += 1
    return False
# The org runner group holding the glaeda minis (glaeda#1222 moved them there).
RUNNER_GROUP = "glaeda-minis"
# The approved GCP Linux pool is an organization runner group as well. Keep
# this allowlist explicit: visible groups are not trusted implicitly.
APPROVED_RUNNER_GROUPS = (RUNNER_GROUP, "cmux-fleet-linux")


@dataclasses.dataclass(frozen=True)
class Settings:
    order: tuple[str, ...] = DEFAULT_ORDER
    max_queued: int = DEFAULT_MAX_QUEUED
    # Owned labels the order named for another Xcode than the lane's pin.
    stale: tuple[str, ...] = ()
    # CI_PR_POOL_QUEUE_ROUNDS; 0 for a caller that does not pass it (E2E, iOS).
    queue_rounds: int = 0


# The dedicated nightly-next builder's label (plans/cmux-next/nightly-builder-DESIGN.md): one mini
# whose job-started hook admits only nightly-next's app build and signed-app verify. It is one
# machine, so the picker offers it only while it is online and free (nightly_build_runner.py), and
# ci-owned-pool-rescue.yml moves a job queued on it past its budget, as on an owned pool.
NIGHTLY_DEDICATED_LABEL = "mac-trusted-nightly"
# The old glaeda-* name, accepted only while the builder still carries it.
NIGHTLY_DEDICATED_LABELS = (NIGHTLY_DEDICATED_LABEL, "glaeda-trusted-next-nightly")


def nightly_dedicated(label: str) -> bool:
    """The dedicated nightly-next builder's label."""
    return (label or "") in NIGHTLY_DEDICATED_LABELS


def plain_pool_label(label: str) -> tuple[str, str]:
    """(plain name, Xcode version) of a legacy owned pool label, or (label, "") for any other.

    `glaeda-root-std-xcode-27.2` -> (`mac-root-std`, `27.2`); side labels become the pool (`mac-std`):
    side runners carry the pool's plain label. gui and session names keep their role.
    """
    match = LEGACY_TO_PLAIN.fullmatch(label or "")
    if not match:
        return ("mac-ios-sim", "") if label == "glaeda-ios-sim" else (label, "")
    head = (label or "").split("-")[1]
    role = head if head in ("root", "gui", "session") else ""
    return "mac-" + (f"{role}-" if role else "") + match["class"], match["version"]


OWNED_NAME_PREFIXES = ("glaeda-", "mac-", "cmux-")


def owned_name(label: str) -> bool:
    """Any owned-fleet label, glaeda-* or plain (mac-*, cmux-*): the one classifier for "owned, not hosted"."""
    return (label or "").startswith(OWNED_NAME_PREFIXES)


def is_aws_label(label: str) -> bool:
    """An AWS pool label (`glaeda-aws-*`, a namespace that is not renamed)."""
    return (label or "").startswith("glaeda-aws-")


def is_side_label(label: str) -> bool:
    """A label of the side runners: `glaeda-side-*`, or a plain pool label (`mac-std`, `mac-light`), which side runners carry."""
    if not persistent(label):
        return False
    role = _role_name(label)
    return role == "side" or (not role and bool(PLAIN_OWNED_LABEL.fullmatch(label)))


def has_role(label: str, roles: Sequence[str]) -> bool:
    """Whether an owned label names one of `roles` (root, side, gui, session), in either vocabulary."""
    return bool(label) and (_role_name(label) in roles or (label == MAC_GUI and bool({"gui", "session"} & set(roles))))


def persistent(label: str) -> bool:
    """An owned pool: its machines outlive the job, so a queued job there can wait for good."""
    return bool(OWNED_LABEL.fullmatch(label or ""))


def sim_first(label: str) -> bool:
    """glaeda's sim-first simulator label (SIM_FIRST_LABEL): not a pool, but a job queued there can wait too."""
    return bool(SIM_FIRST_LABEL.fullmatch(label or ""))


def sim_first_label(pr_xcode_app: str | None) -> str:
    """The sim-first label for the lane's Xcode pin (`glaeda-sim-xcode-26.6`), or "" without one."""
    match = XCODE_APP.search(pr_xcode_app or "")
    return f"glaeda-sim-xcode-{match.group(1)}" if match else ""


def _role_name(label: str) -> str:
    """Return an owned label's role, including an optional fleet namespace."""
    parts = (label or "").split("-")
    return next((role for role in ROLE_NAMES if role in parts[1:3]), "")


def owned_class(label: str) -> str:
    """Return an owned label's class, or ``""`` for another label."""
    parts = (label or "").split("-")
    return next((name for name in RUN_CLASSES if name in parts), "")


def root_pool_label(label: str) -> bool:
    """Whether ``label`` is a root label for a namespaced owned pool."""
    return persistent(label) and _role_name(label) == "root"


def root_label(label: str) -> str:
    """The root runners' label for an owned pool label, or "" for any other label."""
    if not persistent(label) or _role_name(label):
        return ""
    return _role_label(label, "root")


def side_label(label: str) -> str:
    """The side runners' label for an owned pool label, or "" for any other label."""
    if not persistent(label) or _role_name(label):
        return ""
    if PLAIN_OWNED_LABEL.fullmatch(label):
        # A plain pool's side runners carry the pool's own label (`mac-std`, `mac-light`).
        return label
    return _role_label(label, "side")


def gui_label(label: str) -> str:
    """The gui runners' label for an owned pool label, or "" for any other label."""
    if not persistent(label) or _role_name(label):
        return ""
    if PLAIN_OWNED_LABEL.fullmatch(label):
        return MAC_GUI
    return _role_label(label, "gui")


def session_label(label: str) -> str:
    """The session runners' label for an owned pool label, or "" for any other label.

    glaeda#1530: a mini's console gui runner carries it beside the gui label,
    and with `guiRunners` 2 the mini runs a session runner carrying only it,
    whose gate does not hold for the gui token or the canonical roots. A job
    that needs a logged-in session but not the console gui token takes it, so
    it runs beside a console GUI job. Callers take it only while a runner
    carries it (side_lane_placement.session_route_label(), the tour's slots
    count), else the gui label.
    """
    if not persistent(label) or _role_name(label):
        return ""
    if PLAIN_OWNED_LABEL.fullmatch(label):
        return MAC_GUI
    return _role_label(label, "session")


def _role_label(label: str, role: str) -> str:
    """Insert a role after an optional namespace and before class metadata."""
    parts = label.split("-")
    try:
        class_index = next(index for index, part in enumerate(parts) if part in RUN_CLASSES or part == "xl")
    except StopIteration:
        return ""
    insert_at = 1 if class_index > 1 and parts[1] == "trusted" else min(2, class_index)
    parts.insert(insert_at, role)
    return "-".join(parts)


def gui_runner(choice: "Choice", owned_slots: Mapping[str, int]) -> str:
    """The label a pick's gui-token jobs (gui_token_job()) take: the pool's gui label, or "" to keep the root label.

    Each mini has one gui token (one console session) but two root runners,
    so on the root label GitHub handed a second GUI job to the mini's other
    root runner, which waited for the token and refused (10 of 17 refusals
    in the hour to 2026-09-26 03:40Z). glaeda gives each mini one gui runner
    (guiRunners) carrying `glaeda-gui-<class>-xcode-<version>`, whose listener
    stops while the gui token or every root is taken, so a GUI job waits in
    GitHub's queue for a mini that can run it. Only on a pool with a root
    count, and only while an online runner carries the gui label (routing_slots(): the
    variable only when the runners cannot be read), so a GUI job never waits on a label no
    runner carries.
    """
    if not choice.root_runner or not persistent(choice.runner):
        return ""
    label = gui_label(choice.runner)
    if label and not is_aws_label(choice.runner) and owned_slots.get(MAC_GUI, 0) > 0:
        # RFD 0185: unified office GUI label across all GUI-capable Macs, replacing narrow glaeda-gui-*-xcode-* subsets.
        return MAC_GUI
    return label if owned_slots.get(label, 0) > 0 else ""


def side_runner(choice: "Choice", owned_slots: Mapping[str, int]) -> str:
    """The label a pick's side lanes take: the pool's side label, or the pool when it is absent live.

    Only on a pool with a root count (the root and side runners are split),
    and only while the pool has machines beyond its root runners (routing_slots(): its
    online runners, or CI_OWNED_POOL_SLOTS when they cannot be read), so a side lane never
    waits on a label no runner carries.
    """
    if not choice.root_runner or not persistent(choice.runner):
        return ""
    if owned_slots.get(choice.runner, 0) <= owned_slots.get(choice.root_runner, 0):
        return ""
    side = side_label(choice.runner)
    # A live runner listing includes a zero for a side label that no online
    # runner carries. Keep the jobs moving on the pool label until a side
    # runner returns; a snapshot does not include zero-valued side labels and
    # retains the configured side-label behavior above.
    if side in owned_slots and owned_slots[side] <= 0:
        return choice.runner
    return side


def light_side_lanes(plan: "RunJobs", runners: Sequence[Mapping[str, Any]], owned_slots: Mapping[str, int],
                     pr_xcode_app: str | None, order: str | None = None) -> tuple[str, tuple[str, ...]]:
    """The light pool's side label and the side lanes of `plan` its idle side runners take now, one per runner.

    release-build (RELEASE_BUILD_JOB), a universal Release compile, is never
    one of them. ("", ()) when none is idle, and always while `owned_slots` (routing_slots()) gives
    the light pool no machines beyond its root runners (side_runner()'s
    rule).
    """
    pools = owned_pools(pr_xcode_app, order)
    requested = tuple(label.strip() for label in (order or "").split(",") if label.strip())
    # The office route has historically used idle light side runners even
    # when the main order omits the light pool. Once a namespaced fleet is
    # named, keep this opportunistic claim in that namespace instead of
    # mixing an AWS run with office side capacity.
    if any(is_aws_label(label) for label in requested):
        light = next((label for label in requested
                      if label in pools and owned_class(label) == LIGHT_CLASS), "")
    else:
        light = next((label for label in pools if owned_class(label) == LIGHT_CLASS), "")
    label = side_label(light)
    if not plan.side or not label or owned_slots.get(light, 0) <= owned_slots.get(root_label(light), 0):
        return "", ()
    # release-build stays with the picked pool: ci-macos.yml gives it only side_runner.
    lanes = idle_placement(runners, label, tuple(key for key in plan.side if key != RELEASE_BUILD_JOB))
    return (label, lanes) if lanes else ("", ())


def pool_label(label: str) -> str:
    """The owned pool a root, side or gui label's runners belong to; any other label unchanged."""
    if label == MAC_GUI:
        # The gui and session runners are the std minis' logged-in runners.
        return "mac-std"
    if not persistent(label):
        return label
    parts = label.split("-")
    for role in ROLE_NAMES:
        if role in parts[1:3]:
            parts.remove(role)
            return "-".join(parts)
    return label


def owned_pools(pr_xcode_app: str | None, order: str | None = None) -> tuple[str, ...]:
    """The owned pool labels for the lane's Xcode pin.

    The ordinary office families are always available to the picker. Namespaced
    families, such as ``glaeda-aws-*``, are opt-in by naming the full pool in
    ``CI_PR_POOL_ORDER``. This keeps headless or cold capacity out of the normal
    office route until its cache and toolchain policy has been verified.
    """
    match = XCODE_APP.search(pr_xcode_app or "")
    if not match:
        return ()
    version = match.group(1)
    base = [f"mac-{name}" for name in RUN_CLASSES]
    requested: list[str] = []
    for raw in (order or "").split(","):
        label = raw.strip()
        if (persistent(label) and not _role_name(label)
                and (label.endswith(f"-xcode-{version}") or PLAIN_OWNED_LABEL.fullmatch(label)) and label not in base):
            requested.append(label)
    return tuple(dict.fromkeys([*base, *requested]))


@dataclasses.dataclass(frozen=True)
class Choice:
    runner: str  # "" keeps every job's own fallback expression
    xcode_app: str  # "" keeps every job's own Xcode pin
    reason: str
    # For a persistent runner only: the Blacksmith pool (the lane's own Xcode)
    # a re-run of failed jobs takes instead, since it reuses this run's pick.
    retry_runner: str = ""
    # For a persistent runner only: its machines free for this run (capped at
    # the run's peak), which place() fills in priority order.
    owned_budget: int = 0
    # For a persistent runner with a root count only: its root label, which
    # the placed root jobs take, and its root runners free for this run.
    root_runner: str = ""
    root_budget: int = 0


@dataclasses.dataclass(frozen=True)
class Routed:
    """Pull request runs created since the snapshot and still in flight.

    `owned` maps an owned pool to the machines the runs it took there need at
    their peak, read from each run's marker. `owned_now` is what they hold
    now (young_charge()): a run younger than a job length has only
    admission and its side lanes, at most REPLAYED_RUN_JOBS, and an older
    one the jobs after admission too, so its whole peak. `ephemeral` counts runs whose
    pick already finished without a marker, so they hold no owned machine.
    `unknown` counts runs whose pick this one cannot see yet; they are
    replayed and charged REPLAYED_RUN_JOBS on an owned pool they could take.
    `owned_runs` counts the runs behind `owned` on each pool. `live_now` and
    `live_runs` are `owned_now` and `owned_runs` for the runs younger than
    LIVE_WINDOW_MINUTES alone (None: not split by age).
    """
    unknown: int = 0
    owned: Mapping[str, int] = dataclasses.field(default_factory=dict)
    ephemeral: int = 0
    owned_now: Mapping[str, int] | None = dataclasses.field(default=None, compare=False)  # None: `owned`
    # None: one run per pool with a peak in `owned`.
    owned_runs: Mapping[str, int] | None = dataclasses.field(default=None, compare=False)
    live_now: Mapping[str, int] | None = dataclasses.field(default=None, compare=False)
    live_runs: Mapping[str, int] | None = dataclasses.field(default=None, compare=False)
    # `unknown` for the runs younger than LIVE_WINDOW_MINUTES alone (None: not split).
    live_unknown: int | None = dataclasses.field(default=None, compare=False)

    def runs(self) -> Mapping[str, int]:
        if self.owned_runs is not None:
            return self.owned_runs
        return {label: 1 for label, peak in self.owned.items() if peak}


def flag(value: str | None) -> bool:
    return (value or "").strip() == "true"


# The job keys `owned_jobs` lists; each workflow job tests for its own key.
ADMISSION_JOB = "admission"


@dataclasses.dataclass(frozen=True)
class RunJobs:
    """A run's macOS jobs by key: compile admission, what runs after it, and beside it."""
    admission: bool
    after: tuple[str, ...]  # after admission, in owned priority order; they reuse its machine
    side: tuple[str, ...]  # beside admission and what follows it

    @property
    def peak(self) -> int:
        return len(self.side) + (max(1, len(self.after)) if self.admission else 0)


# A full suite with every side lane: what a run whose routing is unknown is charged.
FULL_RUN = RunJobs(True, ("cli-product",), ("remote-daemon", "swift-package"))


def run_plan(*, macos: str | None, full_suite: str | None,
             remote_daemon: str | None, swift_packages: str | None = None,
             release_build: str | None = None) -> RunJobs:
    """This run's macOS jobs, from the changes job's routing.

    Counted high on purpose: compile admission is assumed to run (the reuse
    checks come later). ci-macos.yml runs admission for a macOS change,
    and cli-product-tests (the shell regressions) after it for a full suite. swift-package-tests is a
    side lane only when package_lane_owned() says it may take the pool;
    `swift_packages` None (a caller that does not pass it) leaves it out.
    release-build is a side lane on a full suite with `release_build` true;
    None leaves it out.
    """
    full = flag(macos) and flag(full_suite)
    side = tuple(key for key, on in (("remote-daemon", flag(remote_daemon)),
                                     (SWIFT_PACKAGE_JOB, package_lane_owned(
                                         full=full, full_suite=full_suite, swift_packages=swift_packages,
                                         release_build=release_build)),
                                     (RELEASE_BUILD_JOB, full and flag(release_build))) if on)
    if not flag(macos):
        return RunJobs(False, (), side)
    return RunJobs(True, ("cli-product",) if full else (), side)


# swift-package-tests (ci-macos.yml): `swift test` per selected package into
# the workspace's .build, which glaeda's hook classes as light (no canonical
# root, no GUI). It runs for a full suite or a change the router attributed to
# a Swift package. With a full suite that also checks the Release build it
# first builds the Ghostty CLI helper against an SDK 15 Xcode, which only the
# Blacksmith macOS 15 image carries (the minis have Xcode 26.6 alone), so only
# a run without that helper build places it on an owned pool.
SWIFT_PACKAGE_JOB = "swift-package"
# ci-macos.yml release-build: the unsigned universal Release app nightly signs,
# into its own workspace DerivedData with the lane's Xcode 26.6 (glaeda's hook
# classes it isolated: no GUI, product, canonical root or secrets). It runs
# after admission and swift-package-tests on its own machine.
RELEASE_BUILD_JOB = "release-build"


def package_lane_owned(*, full: bool, full_suite: str | None, swift_packages: str | None,
                       release_build: str | None) -> bool:
    """swift-package-tests runs in this run and needs no SDK 15 Xcode, so an owned Mac can take it.

    `release_build` None (a caller that does not pass it) counts as a helper
    build under a full suite: the safe side.
    """
    runs = full or flag(swift_packages)
    helper = flag(full_suite) and (release_build is None or flag(release_build))
    return runs and not helper


def run_jobs(**routing: str | None) -> int:
    """Most macOS machines this run holds at once, from the changes job's routing (run_plan)."""
    return run_plan(**routing).peak


# Owned placement priority: the heavy compile, then light jobs.
# release-build is not light (a 15-minute universal compile), but it follows
# cli-product: it is the side lane that saves the most Blacksmith time.
LIGHT_JOBS = ("cli-product", RELEASE_BUILD_JOB, "remote-daemon", SWIFT_PACKAGE_JOB)
# glaeda's canonical-root jobs: admission and every job after it (RunJobs.after:
# cli-product-tests). The side lanes are not.
ROOT_JOBS = "admission, cli-product"
# The side lanes (RunJobs.side): light, no canonical root; they take side_runner() on a pool with a root count.
SIDE_LANE_JOBS = ("remote-daemon", SWIFT_PACKAGE_JOB, RELEASE_BUILD_JOB)


def gui_token_job(key: str) -> bool:
    """A job that holds the mini's one gui token, so it takes the gui label (gui_runner()) where there is one.

    cli-product-tests needs no console session. It ran the Swift CLI's XCTest
    bundle through the runner user's one testmanagerd, which glaeda serializes
    with the gui token (glaeda#1281, class `product`); it now runs only shell
    regressions, but glaeda still classes it `product`, so it keeps the label. On the root label it met a mini whose gui
    token another job held, waited 240 s and was refused (cmux runs
    36314100892 and 36316398822, 2026-09-27).
    """
    return key == "cli-product"


def priority(key: str) -> tuple[int, int]:
    if key == ADMISSION_JOB:
        return 0, 0
    return 1, LIGHT_JOBS.index(key)


def owned_peak(plan: RunJobs) -> int:
    """The machines a run holds on an owned pool when every job that may take one does."""
    return place(plan, plan.peak)[1]


def root_held(plan: RunJobs, keys: Sequence[str], gui_runners: bool = False) -> int:
    """The root runners `keys` hold at peak: admission, then the jobs after it (ROOT_JOBS).

    With `gui_runners` (the pool's gui-token jobs take its gui label, gui_runner()),
    those jobs (gui_token_job()) hold no root runner."""
    after = sum(1 for key in keys if key in plan.after and not (gui_runners and gui_token_job(key)))
    return max(1, after) if ADMISSION_JOB in keys else after


def root_peak(plan: RunJobs, gui_runners: bool = False) -> int:
    """The root runners a run holds on an owned pool when every job that may take one does."""
    return root_held(plan, place(plan, plan.peak)[0], gui_runners)


def root_demand(root_jobs: int | Mapping[str, int], label: str) -> int:
    """The root-runner demand for ``label`` from a scalar or per-pool map."""
    if isinstance(root_jobs, Mapping):
        return max(0, int(root_jobs.get(label) or 0))
    return max(0, int(root_jobs))


def place(plan: RunJobs, budget: int,
          root_budget: int | None = None, gui_runners: bool = False) -> tuple[tuple[str, ...], int]:
    """The jobs that take the owned pool with `budget` machines free, and the machines they hold at peak.

    Jobs are taken in priority() order while the run's owned peak stays within
    `budget`: the side lanes (beside admission) plus the larger of admission
    and the jobs after it, which reuse its machine. A job that does not fit is
    skipped, and a later one that does is still taken. Admission comes first,
    so a run whose admission is not placed places nothing after it. With `root_budget` (a pool
    with a root count), the root runners held (root_held()) stay within it too.
    """
    chosen: list[str] = []

    def held(keys: Sequence[str]) -> int:
        side = sum(1 for key in keys if key in plan.side)
        after = sum(1 for key in keys if key in plan.after)
        return side + (max(1, after) if ADMISSION_JOB in keys else after)

    keys = ((ADMISSION_JOB,) if plan.admission else ()) + plan.after + plan.side
    for key in sorted(keys, key=priority):
        if key in plan.after and ADMISSION_JOB not in chosen:
            continue
        if held([*chosen, key]) <= max(0, budget) and (
                root_budget is None or root_held(plan, [*chosen, key], gui_runners) <= max(0, root_budget)):
            chosen.append(key)
    return tuple(chosen), held(chosen)


def settings(overflow: str | None, order: str | None, max_queued: str | None,
             owned: str | None = None, pr_xcode_app: str | None = None,
             queue_rounds: str | None = None) -> Settings | None:
    """Settings from repository variables; None when turned off or invalid.

    `queue_rounds` is CI_PR_POOL_QUEUE_ROUNDS as the workflow passes it ("" when
    unset, which means DEFAULT_QUEUE_ROUNDS). None, from a caller that never
    reads it (the E2E and iOS pickers), means no rounds.

    Owned pools are dropped from the order unless `owned` is "1", even when
    CI_PR_POOL_ORDER names them, so one variable turns the fleet on and off.
    An owned label for another Xcode than the lane's pin is dropped too and
    reported, so a moved pin never turns off the Blacksmith preference.
    """
    if (overflow or "").strip() == "0":
        return None
    use_owned = (owned or "").strip() == "1"
    # A namespaced family is opt-in through the explicit order. Keep the
    # default office-first route unchanged when the order is unset.
    current = owned_pools(pr_xcode_app, order)
    default = (current + DEFAULT_ORDER) if use_owned else DEFAULT_ORDER
    labels = tuple(label.strip() for label in (order or "").split(",") if label.strip()) or default
    if not use_owned:
        # Dropped before validation: a fork run reads the order without the
        # lane's Xcode pin, and must not lose the Blacksmith preference to it.
        labels = tuple(label for label in labels if not persistent(label))
        if not labels:
            return None
    stale = tuple(label for label in labels if persistent(label) and label not in current)
    labels = tuple(label for label in labels if label not in stale)
    if not labels:
        return None
    if len(set(labels)) != len(labels) or any(label not in POOLS and label not in current for label in labels):
        return None
    try:
        limit = int(max_queued) if (max_queued or "").strip() else DEFAULT_MAX_QUEUED
    except ValueError:
        return None
    if limit < 0:
        return None
    allowed = parse_queue_rounds(queue_rounds) if queue_rounds is not None else 0
    if allowed is None:
        return None
    return Settings(labels, limit, stale, allowed)


def parse_queue_rounds(value: str | None) -> int | None:
    """CI_PR_POOL_QUEUE_ROUNDS: whole rounds, 0 to MAX_QUEUE_ROUNDS (more is clamped); "" is the default.

    None when invalid (not a whole number, or negative).
    """
    raw = (value or "").strip()
    if not raw:
        return DEFAULT_QUEUE_ROUNDS
    try:
        rounds = int(raw)
    except ValueError:
        return None
    return min(rounds, MAX_QUEUE_ROUNDS) if rounds >= 0 else None


def parse_time(value: str | None) -> dt.datetime | None:
    if not value:
        return None
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def snapshot_age_minutes(snapshot: Mapping[str, Any], now: dt.datetime) -> float | None:
    generated = parse_time(str(snapshot.get("generated_at") or ""))
    if generated is None:
        return None
    return (now - generated).total_seconds() / 60


def slots(raw: str | None, pr_xcode_app: str | None = None) -> dict[str, int]:
    """CI_OWNED_POOL_SLOTS: owned pool label -> machines. Anything malformed counts as none."""
    return _slots(raw, pr_xcode_app)[0]


def routing_slots(raw: str | None, pr_xcode_app: str | None,
                  runners: Sequence[Mapping[str, Any]] | None,
                  order: str | None = None) -> dict[str, int]:
    """The owned labels that route, with their machines: the online runners carrying each when the runners
    were read (`runners`), else CI_OWNED_POOL_SLOTS (slots()).

    The variable used to decide whether a pool routes its root jobs to the root label, its GUI jobs to the
    gui label and its side lanes to the side label even when the runners API gave the live answer, so a
    hand-set count could route jobs to a label no runner online carries, or keep them off one that every
    mini carries. With the runners read, a label routes while one online runner carries it; the variable
    is only the fallback when they cannot be read (the capacity counts in live_pools() already were).
    """
    if runners is None:
        return slots(raw, pr_xcode_app)
    # One entry per label: a plain pool's side and gui labels repeat across pools and would count twice.
    labels = list(dict.fromkeys(label for pool_name in owned_pools(pr_xcode_app, order)
                                for label in (pool_name, root_label(pool_name), side_label(pool_name),
                                              gui_label(pool_name))))
    online = live_online(runners, list(dict.fromkeys([*labels, MAC_GUI])))
    # Keep zero-valued side labels so side_runner() can distinguish a live
    # listing with no side capacity from the snapshot fallback.
    return {label: count for label, count in online.items()
            if count > 0 or _role_name(label) == "side"}


def capability_slots(raw: str | None) -> dict[str, int]:
    """CI_OWNED_POOL_SLOTS: capability label -> machines carrying it (`{"glaeda-ios-sim": 2}`)."""
    try:
        data = json.loads((raw or "").strip() or "{}")
    except ValueError:
        return {}
    if not isinstance(data, Mapping):
        return {}
    return {str(label): count for label, count in data.items()
            if str(label) in CAPABILITY_LABELS and isinstance(count, int) and not isinstance(count, bool) and count > 0}


def slot_problems(raw: str | None, pr_xcode_app: str | None = None) -> list[str]:
    """Why CI_OWNED_POOL_SLOTS, or an entry of it, counts as no machines.

    The picker treats all of these as zero slots, which is safe but silent: a
    mistyped label or a count of "11" or 11.0 just leaves the pool unused.
    main() turns each one into a workflow error annotation.
    """
    return _slots(raw, pr_xcode_app)[1]


def _slots(raw: str | None, pr_xcode_app: str | None = None) -> tuple[dict[str, int], list[str]]:
    # Accepted forms, so a plausible value never silently means "no minis":
    #   {"glaeda-std-xcode-26.6": 40}  a full label
    #   {"std": 40, "light": 4}        a class, for the lane's Xcode pin
    #   40                             the std class, for the lane's Xcode pin
    #   {"root-std": 10}               a class's root runners, one per mini
    #   {"glaeda-root-std-xcode-26.6": 10}  (root_label()), beside its pool
    #   {"gui-std": 10}                a class's gui runners, one per mini (gui_runner())
    #   {"session-std": 20}            the runners carrying a class's session label (session_label()),
    #                                  up to guiRunners per mini, so not bounded by its machines
    #   {"glaeda-ios-sim": 2}          a capability label (capability_slots()), no pool
    text = (raw or "").strip()
    if not text:
        return {}, []
    try:
        data = json.loads(text)
    except ValueError as error:
        return {}, [f"{SLOTS_VARIABLE} is not JSON ({error})"]
    if isinstance(data, int) and not isinstance(data, bool):
        data = {"std": data}
    if not isinstance(data, Mapping):
        return {}, [f"{SLOTS_VARIABLE} is not a JSON object or a whole number"]
    match = XCODE_APP.search(pr_xcode_app or "")
    counted, by_class, problems = {}, {}, []
    # A full label is more specific than its class, even when its own count is
    # invalid: that entry is reported, never replaced by the class count.
    explicit = {plain_pool_label(str(label))[0] for label in data if persistent(plain_pool_label(str(label))[0])}
    legacy_versions: set[str] = set()
    for label, count in data.items():
        label = raw_label = str(label)
        label, legacy_version = plain_pool_label(label)
        if legacy_version:
            legacy_versions.add(legacy_version)
        if not isinstance(count, int) or isinstance(count, bool) or count <= 0:
            problems.append(f"{SLOTS_VARIABLE} entry {label!r} has {count!r} machines, not a positive whole number")
        elif raw_label.startswith("side-") or _role_name(raw_label) == "side":
            # Side runners are a pool's machines less its root runners (side_runner()), so a count is a mistake.
            problems.append(f"{SLOTS_VARIABLE} entry {label!r} names side runners, which are counted "
                            "as the pool's machines less its root runners")
        elif label in CAPABILITY_LABELS:
            continue
        elif persistent(label):
            counted[label] = count
        elif PLAIN_OWNED_LABEL.fullmatch(f"mac-{label}"):
            full = f"mac-{label}"
            if full not in explicit:
                by_class[full] = count
        elif label == MAC_GUI:
            counted[label] = count
        else:
            problems.append(f"{SLOTS_VARIABLE} entry {label!r} is not an owned pool label "
                            "(mac-[root-|gui-|session-]<class>) or class (std, light, xl, root-std, gui-std, ...)")
    # A full label is more specific than its class, so it wins.
    counted = {**by_class, **counted}
    for label, count in list(counted.items()):
        # Each root or gui runner is one of its pool's machines, so a larger count is a typo.
        machines = counted.get(pool_label(label), 0)
        role = _role_name(label)
        if role in ("root", "gui") and count > machines:
            kind = role
            problems.append(f"{SLOTS_VARIABLE} gives {label} {count} {kind} runners, more than the "
                            f"{machines} machines of {pool_label(label)}")
            del counted[label]
    # Plain names give gui and session runners one label (mac-gui): their counts add up there.
    for label in [name for name in counted if PLAIN_OWNED_LABEL.fullmatch(name) and _role_name(name) in ("gui", "session")]:
        counted[MAC_GUI] = counted.get(MAC_GUI, 0) + counted.pop(label)
    # The picker only takes labels for the pin's Xcode (owned_pools()), so slots that all name another
    # version read as no owned machines: every owned PR job goes to Blacksmith and the media tour, which
    # never falls back, is skipped (2026-11-28: CMUX_CI_XCODE_APP_PR moved to Xcode_27.2 while every slot
    # still named 26.6; nightly media runs from 22:26Z toured nothing).
    if match and counted and legacy_versions:
        # Legacy keys name an Xcode; the plain names do not, so the pin check only judges the legacy ones.
        suffix = f"-xcode-{match.group(1)}"
        if match.group(1) not in legacy_versions:
            versions = sorted(legacy_versions)
            problems.append(f"xcode-pin-missing: {SLOTS_VARIABLE} names owned pools only for Xcode "
                            f"{', '.join(versions)}, but {PR_XCODE_VARIABLE} pins Xcode {match.group(1)}, "
                            "so no receipt-backed pool routes; renew the class receipts before moving the pin")
        # The media tour needs a session or gui runner (cmux_next_media_runner.py), so a pin whose version
        # has only plain slots leaves it none: runs 46407060369 and 46409970234 (2026-11-30) had one
        # glaeda-std-xcode-27.2 slot for the 27.2 pin, every gui label on xcode-26.6, and no tour.
        # Slots naming no gui or session label at all predate those roles and say nothing about them.
    return counted, problems


def _xcode_key(version: str) -> tuple[int, ...]:
    parts = [int(part) for part in version.split(".")]
    while len(parts) > 1 and parts[-1] == 0:
        parts.pop()
    return tuple(parts)


def routable_xcode_app(pr_xcode_app: str | None, raw_slots: str | None) -> tuple[str, str]:
    """Keep the configured Xcode pin until a receipt-backed pool advertises it.

    A stale pin must not be rewritten to an older pool Xcode because that lets a job that requested 27.2
    build with 26.6. The repository-variable check reports the same mismatch before the pin rollout.
    """
    pin = (pr_xcode_app or "").strip()
    match = XCODE_APP.search(pin)
    if not match:
        return pin, ""
    counted, _ = _slots(raw_slots, pin)
    machines: dict[str, int] = {}
    for label, count in counted.items():
        if persistent(label) and "-xcode-" in label:
            version = label.rsplit("-xcode-", 1)[1]
            machines[version] = machines.get(version, 0) + count
    if not machines or any(_xcode_key(version) == _xcode_key(match.group(1)) for version in machines):
        return pin, ""
    versions = ", ".join(sorted(machines, key=_xcode_key))
    return pin, (f"xcode-pin-missing: {PR_XCODE_VARIABLE} pins Xcode {match.group(1)}, but {SLOTS_VARIABLE} "
                 f"names receipt-backed pools only for Xcode {versions}; no owned runner is eligible until "
                 "the class receipts and pool labels move")


def pool(snapshot: Mapping[str, Any], label: str, owned_slots: Mapping[str, int] | None = None) -> Mapping[str, int]:
    """One pool's counts; a pool the janitor saw no job on is empty, not unknown.

    `capacity` is the Blacksmith plan capacity for that label and the slot
    count for an owned pool (0 when CI_OWNED_POOL_SLOTS gives it none). `committed` is
    what the janitor counted the runs holding an owned pool to need at their
    peak, including jobs they have not created yet.
    """
    entry = (snapshot.get("pools") or {}).get(label) or {}
    counts = {key: int(entry.get(key) or 0)
              for key in ("queued", "running", "reserved_queued", "oldest_queued_minutes", "committed")}
    if "future" in entry:
        counts["future"] = int(entry.get("future") or 0)
    counts["capacity"] = (int((owned_slots or {}).get(label) or 0) if persistent(label)
                           else BLACKSMITH_CAPACITIES.get(label, POOL_CAPACITY))
    counts["cold"] = int(cold(label))
    return counts


def describe(snapshot: Mapping[str, Any], label: str, owned_slots: Mapping[str, int] | None = None) -> str:
    counts = pool(snapshot, label, owned_slots)
    text = f"{label}: {counts['queued']} queued, {counts['running']} running"
    if persistent(label):
        text += f" of {counts['capacity']} slots"
    if counts["queued"]:
        text += f", oldest {counts['oldest_queued_minutes']} min"
    if counts["reserved_queued"]:
        text += f", {counts['reserved_queued']} release/nightly queued"
    return text


def effective_queue(counts: Mapping[str, int], added: int) -> int:
    """Queued jobs once `added` more arrive: they fill the pool's idle slots first.

    A pool with jobs queued is already full, so everything added queues. One
    with none queued has capacity - running idle slots to fill first.
    """
    idle = 0 if counts["queued"] else max(0, counts.get("capacity", POOL_CAPACITY) - counts["running"])
    return counts["queued"] + max(0, added - idle)


def cold(label: str) -> bool:
    """A pool whose Xcode is not the lane's pin, so no DerivedData seed matches it."""
    return bool(POOLS.get(label))


# Typical minutes of one job on a pool: what one round of its queue costs.
# Compile admission, the longest job, took a median 638 s on the minis and
# about 10 minutes on the 6vcpu pools (2026-09-25); a 12vcpu job runs about
# twice as fast.
JOB_MINUTES = {LARGE_RUNNER: 5}
DEFAULT_JOB_MINUTES = 10


def job_minutes(label: str) -> int:
    return JOB_MINUTES.get(pool_label(label), DEFAULT_JOB_MINUTES)


def expected_wait(label: str, counts: Mapping[str, int], arriving: int) -> float:
    """Minutes the last of `arriving` more jobs waits on a pool: its queue in rounds, times a job's length.

    A cold pool (cold()) counts COLD_ROUNDS more, for the compile it runs cold.
    """
    return rounds(counts, effective_queue(counts, arriving)) * job_minutes(label)


def young_charge(peak: int, age_minutes: float | None) -> int:
    """What a run holds now: admission and its side lanes while younger than a job, then its whole peak."""
    if age_minutes is not None and age_minutes < DEFAULT_JOB_MINUTES:
        return min(peak, REPLAYED_RUN_JOBS)
    return peak


def run_age_minutes(run: Mapping[str, Any], now: dt.datetime) -> float | None:
    created = parse_time(str(run.get("created_at") or ""))
    return None if created is None else (now - created).total_seconds() / 60


def owned_free(counts: Mapping[str, int], added_runs: int, taken_since: int = 0) -> int:
    """Machines of an owned pool still free once `added_runs` more runs took theirs.

    Taken is the larger of the jobs the janitor saw and what the runs holding
    the pool will need at their peak, so a run whose later jobs do not exist
    yet still counts them. `taken_since` is the known peak of the runs that
    took the pool since the snapshot, from their markers. Each run replayed
    since the snapshot is charged REPLAYED_RUN_JOBS, since its own peak is
    unknown here. The kill switch (rounds 0) uses exactly this.
    """
    taken = max(counts["running"] + counts["queued"], counts.get("committed", 0))
    return counts.get("capacity", 0) - taken - taken_since - added_runs * REPLAYED_RUN_JOBS


def owned_room(label: str, counts: Mapping[str, int], added_jobs: int, taken_peak: int, taken_now: int,
               queue_rounds: int, limit_minutes: float) -> int:
    """How many more jobs an owned label takes for this run.

    Rounds 0 (the kill switch): its machines free now, counting every run's
    peak (owned_free()), as before. Otherwise the smaller of:

    - wait: the jobs that start within `limit_minutes`, from what holds the
      label now: jobs running and queued, `taken_now` for the runs since the
      snapshot (young_charge()) and `added_jobs` for those replayed. Past
      the free machines, a job at queue place q waits about q / machines
      rounds, so limit x machines / job_minutes() places are allowed. A run's
      jobs after admission that do not exist yet hold no machine, so a later
      run may take the idle ones and those jobs queue behind it.
    - bound: machines x (1 + rounds) less everything the runs holding it will
      need at their peak (the janitor's `committed`, or `future` read live,
      and `taken_peak` since the snapshot). So the queue those jobs join
      never grows past `queue_rounds` rounds, however many runs arrive.
    """
    capacity = counts.get("capacity", 0)
    busy = counts["running"] + counts["queued"]
    if not queue_rounds:
        return capacity - max(busy, counts.get("committed", 0)) - taken_peak - added_jobs
    places = int(max(0.0, limit_minutes) * capacity / job_minutes(label) + 1e-9)
    wait = capacity + places - busy - taken_now - added_jobs
    committed = counts.get("future", counts.get("committed", 0))
    bound = capacity * (1 + queue_rounds) - max(busy, committed) - taken_peak - added_jobs
    return min(wait, bound)


def snapshot_problem(snapshot: Any, now: dt.datetime) -> str:
    """Why decide() would not read `snapshot` (missing, undated, stale or without pools), or ""."""
    if not isinstance(snapshot, Mapping) or not snapshot.get("generated_at"):
        return "no readable pool snapshot"
    if not isinstance(snapshot.get("pools"), Mapping):
        return "malformed pool snapshot"
    age = snapshot_age_minutes(snapshot, now)
    if age is None or age < -5 or age > MAX_SNAPSHOT_MINUTES:
        return f"pool snapshot is stale or undated (age {age if age is None else round(age)} min)"
    return ""


def iso(moment: dt.datetime) -> str:
    return moment.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# A Mac's budget (RFD 0106 step 9, packing the Macs): a std mini has 14 cores and 48 GiB. A job takes the
# cores and GiB of its class: a compile or test 8 cores and 16 GiB, a light job 4 and 8. Runners on one mini
# (`<mini>-glaeda-<K>`) share that budget, so a second compile does not fit beside the first.
MAC_CORES = 14
MAC_GIB = 48
JOB_SIZE = {"heavy": (8, 16), "light": (4, 8)}


def job_size(names: Collection[str]) -> tuple[int, int]:
    """The (cores, GiB) a job on a runner with these labels takes."""
    return JOB_SIZE["light" if any("light" in name for name in names) else "heavy"]


def live_owned_free(runners: Sequence[Mapping[str, Any]], labels: Sequence[str], *, packed: bool = True) -> dict[str, int]:
    """Runners online, not busy and carrying each owned label, that their Mac has the cores and RAM to run a job on.

    A runner counts while the cores and GiB its busy neighbours on the same mini leave cover a job of its
    label's class; a runner alone on its host always counts. `packed=False` counts every idle runner (the iOS
    pool, whose runners drive simulators, not a Mac's cores).
    """
    free = {label: 0 for label in labels}
    used: dict[str, tuple[int, int]] = {}
    for runner in runners:
        member = runner_member(str(runner.get("name") or "")) if packed else ""
        if member and runner.get("status") == "online" and runner.get("busy"):
            cores, gib = job_size(runner_labels(runner))
            before = used.get(member, (0, 0))
            used[member] = (before[0] + cores, before[1] + gib)
    taken: dict[tuple[str, str], tuple[int, int]] = {}
    for runner in runners:
        if runner.get("status") != "online" or runner.get("busy"):
            continue
        member = runner_member(str(runner.get("name") or "")) if packed else ""
        for label in labels:
            if not carries_office_pool_label(runner, label):
                continue
            if member:
                cores, gib = job_size((label,))
                spent = taken.get((member, label), (0, 0))
                have = used.get(member, (0, 0))
                if have[0] + spent[0] + cores > MAC_CORES or have[1] + spent[1] + gib > MAC_GIB:
                    continue
                taken[(member, label)] = (spent[0] + cores, spent[1] + gib)
            free[label] += 1
    return free


def idle_placement(runners: Sequence[Mapping[str, Any]], label: str, jobs: Sequence[str]) -> tuple[str, ...]:
    """The first of `jobs` that `label`'s runners idle now take, one job per idle runner: no job queues.

    The no-queue rule for jobs placed on an owned label as they start: the light
    side lanes here (light_side_lanes()), and the macOS jobs of a side-lane
    workflow, which has no picker (side_lane_placement.py). The rest keep their
    fallback. An idle runner counts only while its Mac has the cores and RAM
    for the job (live_owned_free()).
    """
    if not label:
        return ()
    return tuple(jobs)[:max(0, live_owned_free(runners, [label])[label])]


def warm_key(commit: str | None) -> str:
    """A commit's warm key (its first 12 hex digits), a `pr-<n>` key as is, or "" for anything else."""
    key = (commit or "").strip().lower()
    key = key if key.startswith("pr-") else key[:12]
    return key if WARM_KEY.fullmatch(key) else ""


def pr_warm_key(number: str | None) -> str:
    """The warm key of pull request NUMBER, or ""."""
    return warm_key(f"pr-{(number or '').strip()}")


def runner_label(name: str) -> str:
    """The static label only runner `name` carries: glaeda-cmux-runner's runner_label()."""
    return RUNNER_LABEL_PREFIX + re.sub(r"[^a-z0-9._-]+", "-", name.lower())


def warm_tiers(merged_onto: str | None, warm: Any, pr_number: str | None = None) -> list[list[str]]:
    """The runners the snapshot's `warm` (owned_warm_state.py) calls warm for this run, best first.

    One tier per key, in warm affinity's order: those whose keys hold
    `merged_onto`'s key, then those holding this pull request's `pr-<n>` (a
    re-push starts from the previous push's build). A runner is listed once,
    in its best tier; empty tiers are dropped.
    """
    kept = warm.get("runners") if isinstance(warm, Mapping) else None
    if not isinstance(kept, Mapping):
        return []
    tiers: list[list[str]] = []
    seen: set[str] = set()
    for key in (warm_key(merged_onto), pr_warm_key(pr_number)):
        if not key:
            continue
        tier = sorted(str(name) for name, entry in kept.items()
                      if isinstance(entry, Mapping) and key in (entry.get("keys") or []) and str(name) not in seen)
        seen.update(tier)
        if tier:
            tiers.append(tier)
    return tiers


def runner_labels(runner: Mapping[str, Any]) -> set[str]:
    return {str(item.get("name")) for item in runner.get("labels") or [] if isinstance(item, Mapping)}


def carries_office_pool_label(runner: Mapping[str, Any], label: str) -> bool:
    """Count generic labels only on their matching fleet namespace.

    AWS runners intentionally carry the generic label for compatibility with
    older installs, but that label must not add AWS capacity to the office
    pool. When the AWS pool is explicitly selected, its namespaced label is
    valid and should count.
    """
    names = runner_labels(runner)
    if label not in names:
        return False
    aws_runner = any(is_aws_label(name) for name in names)
    if label == MAC_GUI:
        return not aws_runner
    if not persistent(label):
        return True
    aws_pool = is_aws_label(label)
    return aws_runner == aws_pool


def pinned_admission(root: str, name: str) -> str:
    """Admission's runs-on labels as JSON: `root` and the static label only runner `name` carries."""
    return json.dumps([root, runner_label(name)], separators=(",", ":"))


def idle_warm_runner(runners: Sequence[Mapping[str, Any]], root: str, tiers: Sequence[Collection[str]]) -> str:
    """The first online, idle `root` runner of the best tier (warm_tiers()) with its own runner_label(), or ""."""
    if not root_pool_label(root):
        return ""
    for tier in tiers:
        for runner in runners:
            if runner.get("status") != "online" or runner.get("busy"):
                continue
            name = str(runner.get("name") or "")
            names = runner_labels(runner)
            if name and name in tier and carries_office_pool_label(runner, root) and runner_label(name) in names:
                return name
    return ""


def warm_admission_runner(runners: Sequence[Mapping[str, Any]], root: str, merged_onto: str | None,
                          warm: Any, pr_number: str | None = None) -> str:
    """Admission's runs-on labels as JSON when an idle `root` runner is warm for this run, else "".

    Warm for this run: its keys hold `merged_onto`'s key, or else this pull
    request's `pr-<n>` key (a re-push starts from the previous push's build).
    `warm` is the snapshot's `warm` (owned_warm_state.py). The runner must
    carry its own runner_label(), or a job naming it would wait forever.
    """
    name = idle_warm_runner(runners, root, warm_tiers(merged_onto, warm, pr_number))
    return pinned_admission(root, name) if name else ""


def distance_routing(env: Mapping[str, str]) -> bool:
    """Whether admission's pin scores every mini's kept builds by distance (warm_distance.distance_route())
    rather than exact keys (route_admission()): vars.CI_OWNED_WARM_DISTANCE, on unless '0'."""
    return (env.get("OWNED_WARM_DISTANCE") or "").strip() != "0"


NON_POOL_RUNNER_RE = re.compile(r"(?:^blacksmith-|^github actions|-tally-|-cv2-|-flv-|-oc-|-el-|-lvr-|\s)", re.IGNORECASE)
DEDICATED_RUNNER_SUFFIX_RE = re.compile(
    r"-(?:glaeda-)?(?:nightly-only(?:-xl)?-[0-9]+|nightly-next|ios-internal|hq-fleet-route|hq-app-probe|trusted-signing|signing-probe)$"
)


def runner_member(name: str, *, all_names: Collection[str] = ()) -> str:
    """The mini a fleet runner runs on: strips `-glaeda[-K]` or clean instance suffix `-K` (resolving against
    `all_names` when provided so digit-ending host names keep their own number), or "" for non-pool/tallied names."""
    if not name:
        return ""
    match = GLAEDA_RUNNER_NAME.fullmatch(name)
    if match:
        return match.group("member")
    if name == "glaeda" or name.startswith("-") or "-glaeda" in name or NON_POOL_RUNNER_RE.search(name):
        return ""
    cleaned = DEDICATED_RUNNER_SUFFIX_RE.sub("", name)
    if cleaned != name:
        return cleaned if cleaned and not cleaned.startswith("-") else ""
    if name == "glaeda" or name.startswith("-") or "-glaeda" in name:
        return ""
    if all_names:
        if any(other.startswith(name + "-") and other[len(name) + 1:].isdigit() for other in all_names):
            return name
        m = re.fullmatch(r"(.+)-[0-9]+", name)
        if m and m.group(1) in all_names:
            return m.group(1)
    return re.sub(r"-[0-9]+$", "", name)


def spread_admission_runner(runners: Sequence[Mapping[str, Any]], root: str,
                            tiers: Sequence[Collection[str]] = (), *, seed: str = "") -> tuple[str, bool]:
    """Admission's runs-on labels as JSON for an idle `root` runner on a mini running no `root` job.

    A std mini has two root runners, and a compile takes either free root, so
    two compiles (8 to 10 of the mini's 14 cores each) can share a mini while
    another mini's root runners sit idle. This picks an empty mini, one none
    of whose online `root` runners is busy, then an idle root runner on it
    that carries its own runner_label().

    Warmth is the mini's: a runner's warm keys cover every root of its mini
    (owned_build_state.py warm-keys), and glaeda's job-started hook gives an
    admission the free root whose stamp is warm for it, whichever root runner
    took the job. So an empty mini with any root runner in the best tier of
    `tiers` (warm_tiers()) comes first, then the next tier's, then any; that
    runner itself when it is idle, else another idle root runner there.
    Among the candidate minis `seed` (the run ID) picks, so runs picking at
    once land on different minis and a mini with more root runners is not
    favored. Returns the labels ("" when no mini is empty) and whether the
    mini is warm.
    """
    if not root_pool_label(root):
        return "", False
    busy: set[str] = set()
    idle: dict[str, list[str]] = {}
    listed: dict[str, set[str]] = {}
    all_runner_names = {str(r.get("name") or "") for r in runners if r.get("name")}
    for runner in runners:
        name = str(runner.get("name") or "")
        member = runner_member(name, all_names=all_runner_names)
        names = runner_labels(runner)
        if not member or not carries_office_pool_label(runner, root):
            continue
        listed.setdefault(member, set()).add(name)
        if runner.get("status") != "online":
            continue
        if runner.get("busy"):
            busy.add(member)
        elif runner_label(name) in names:
            idle.setdefault(member, []).append(name)
    empty = {member: sorted(names) for member, names in idle.items() if member not in busy}
    if not empty:
        return "", False
    tier: Collection[str] = ()
    members: list[str] = []
    for tier in tiers:
        members = sorted(member for member in empty if listed[member] & set(tier))
        if members:
            break
    warm = bool(members)
    members = members or sorted(empty)
    member = members[int(hashlib.sha256(seed.encode()).hexdigest(), 16) % len(members) if seed else 0]
    name = next((name for name in empty[member] if warm and name in tier), empty[member][0])
    return pinned_admission(root, name), warm


def live_online(runners: Sequence[Mapping[str, Any]], labels: Sequence[str]) -> dict[str, int]:
    """Runners online and carrying each owned label, busy or idle: its live capacity."""
    online = {label: 0 for label in labels}
    for runner in runners:
        if runner.get("status") != "online":
            continue
        for label in labels:
            if carries_office_pool_label(runner, label):
                online[label] += 1
    return online


def live_pools(snapshot: Mapping[str, Any], idle: Mapping[str, int], slot_counts: Mapping[str, int],
               older: Mapping[str, int], online: Mapping[str, int] | None = None,
               age_minutes: float | None = None) -> tuple[Mapping[str, Any], dict[str, int]]:
    """The snapshot with each owned label's counts read live, and the owned capacities.

    A label's capacity is its online runners (`online`, live_online()): the
    hand-set CI_OWNED_POOL_SLOTS drifts from what is registered, and an
    offline runner takes no job. Without `online` it is the variable's count,
    or the idle runners when those are more (a label without a count), and
    an offline machine counts as running. What is not idle is running. The
    runners API shows no queue:
    a label with an idle runner has none, and one without counts the
    snapshot's queue plus `older`: the jobs of the runs that took the pool
    since the snapshot and before the live window that may still wait there
    (pull request CI passes one per run, its admission). The snapshot's queue
    is drained by what the label's machines finished in the `age_minutes`
    since it was taken, past the first half job length, a job each per
    job_minutes(): charged whole, a
    12-minute-old count of 26 on 19 root runners called them full while
    their jobs waited at most 17 minutes (p90 10) from 07:00 to 10:30Z on
    2026-09-28, and 30% of admissions went to Blacksmith, which queued them
    for a median 26 minutes.

    The snapshot's `committed` (every in-flight run's peak) is not charged:
    charging it kept runs off idle minis ("0 of 19 root runners free" and
    "every pool is full" while 12.7k unit-min of owned time sat idle beside
    Blacksmith work on 2026-09-25). It remains the fallback when the runners
    cannot be read. `future` is 0, so the queue bound (owned_room()) counts
    what holds the label now plus what choose() passes: the peaks of runs
    younger than DEFAULT_JOB_MINUTES, less what they already hold.

    A root label counts only while `slot_counts` (routing_slots(): the online
    runners carrying it, or CI_OWNED_POOL_SLOTS when they cannot be read) has
    it, which is what turns root routing on (root_label()).
    """
    pools = dict(snapshot.get("pools") or {})
    capacity: dict[str, int] = {}
    for label, count in idle.items():
        if root_pool_label(label) and label not in slot_counts:
            continue
        free = max(0, int(count))
        if online is not None and label in online:
            capacity[label] = max(int(online[label]), free)
        else:
            capacity[label] = max(int(slot_counts.get(label) or 0), free)
        seen = (pools.get(label) or {}) if isinstance(pools.get(label), Mapping) else {}
        # Nothing counts as finished in the first half job length: a snapshot taken
        # just after every runner started a job sees none of them done minutes later.
        started = max(0.0, (age_minutes or 0.0) - job_minutes(label) / 2)
        drained = capacity[label] * started / job_minutes(label)
        waiting = max(0, math.ceil(int(seen.get("queued") or 0) - drained - 1e-9))
        queued = 0 if free else waiting + max(0, int(older.get(pool_label(label), 0)))
        pools[label] = {"queued": queued, "running": capacity[label] - free, "committed": 0, "future": 0}
    return {**snapshot, "pools": pools}, capacity


@dataclasses.dataclass(frozen=True)
class Pick:
    label: str
    # "owned": an owned pool holds this run's jobs within `limit` minutes;
    # "free": a Blacksmith pool with headroom (queueing off); "wait": the
    # Blacksmith pool with the least expected wait; "fallback": every pool full.
    how: str
    room: int = 0  # owned only: this run's jobs it starts within `limit`
    root_room: int | None = None  # owned with a root count only
    limit: float = 0.0  # owned only: the wait allowed there, in minutes
    blacksmith_wait: float | None = None  # the least expected wait on Blacksmith, when queueing
    # Split only: admission's expected wait for a root runner past the queue bound, and its wait on
    # Blacksmith, when it queues for the root runner because that is shorter (pick()).
    root_wait: float | None = None
    admission_blacksmith_wait: float | None = None


def pick(load: Mapping[str, Mapping[str, int]], added: Mapping[str, int], usable: Sequence[str],
         max_queued: int, jobs: int = MAX_RUN_JOBS, split: bool = False,
         roots: Mapping[str, Mapping[str, int]] | None = None,
         root_jobs: int | Mapping[str, int] = 0,
         queue_rounds: int = 0, taken: Mapping[str, int] | None = None,
         taken_now: Mapping[str, int] | None = None,
         compared_jobs: int | None = None, root_taken: Mapping[str, int] | None = None,
         root_taken_now: Mapping[str, int] | None = None) -> Pick:
    """The rule itself. `added` counts runs replayed since the snapshot on each pool.

    With `queue_rounds` (CI_PR_POOL_QUEUE_ROUNDS) above 0: an owned pool, in
    order, when the jobs it would place there start within `queue_rounds`
    job lengths and within the queue bound (owned_room()), whatever
    Blacksmith's expected wait (Blacksmith is overflow), the first one whose
    machines (and root runners) are free for the run now ahead of the first
    it would queue on; else the Blacksmith
    pool with the least expected wait (expected_wait()), the earlier in
    order on a tie. `taken` is the
    peak of the runs since the snapshot that took each owned pool, by their
    markers, and `taken_now` what they hold now (young_charge()).
    `root_taken` and `root_taken_now` are the same for the root runners
    (None: `taken` and `taken_now`); a newer run holds fewer root runners
    than machines (choose()). A
    replayed run counts REPLAYED_RUN_JOBS on an owned pool and one on its
    root runners and on Blacksmith. `compared_jobs` (default `jobs`) is how
    many jobs Blacksmith's wait (reported, not compared) is read at: a
    replayed run takes the pool with one job but has REPLAYED_RUN_JOBS at once.

    With 0, the old rule: an owned pool only with machines free now, the
    first Blacksmith pool with a free machine (or at most max_queued
    queued), else the shortest queue in rounds.

    An owned pool fits while it holds all `jobs` (and, with a root count,
    `root_jobs` on its root runners). With `split`, when none does, the owned
    pool with the most room holds what fits (place()). An owned pool is never
    the fallback.
    """
    roots, taken, taken_now = roots or {}, taken or {}, taken_now if taken_now is not None else taken or {}
    root_taken = taken if root_taken is None else root_taken
    root_taken_now = taken_now if root_taken_now is None else root_taken_now
    blacksmith = [label for label in usable if not persistent(label)]
    # Which Blacksmith pool: by its wait for this run's admission.
    waits = {label: expected_wait(label, load[label], added.get(label, 0) + 1) for label in blacksmith}
    best = min(blacksmith, key=lambda label: (waits[label], blacksmith.index(label))) if blacksmith else ""
    # Owned or Blacksmith: the wait of this run's last job on each side, so an
    # owned pool is measured against Blacksmith holding the same jobs.
    compared = max(1, jobs if compared_jobs is None else compared_jobs)
    whole = min((expected_wait(label, load[label], added.get(label, 0) + compared) for label in blacksmith),
                default=float("inf"))
    rooms: dict[str, Pick] = {}
    for label in usable:
        if not persistent(label):
            continue
        # Fleet first: an owned pool may queue its full allowance whatever
        # Blacksmith's wait looks like. That wait comes from a snapshot up to
        # MAX_SNAPSHOT_MINUTES old and is 0 whenever a Blacksmith pool showed
        # a free machine, which sent runs off minis busy for a few minutes
        # (2026-09-25: 2.5k Blacksmith job-min on "0 of 19 root runners free").
        limit = float(queue_rounds * job_minutes(label))
        peak, now = taken.get(label, 0), taken_now.get(label, 0)
        room = owned_room(label, load[label], added[label] * REPLAYED_RUN_JOBS, peak, now, queue_rounds, limit)
        root_room = (owned_room(label, roots[label], added[label], root_taken.get(label, 0),
                                root_taken_now.get(label, 0), queue_rounds, limit)
                     if label in roots else None)
        rooms[label] = Pick(label, "owned", room, root_room, limit, whole if best and queue_rounds else None)
    # A run with no owned job left (its side lanes on the light side runners) needs no room.
    fits = [label for label, room in rooms.items() if room.room >= jobs
            and (room.root_room is None or root_demand(root_jobs, label) <= 0
                 or room.root_room >= root_demand(root_jobs, label))]
    if queue_rounds:
        # An owned pool the run starts on now beats an earlier one it would
        # queue on: with the rounds, std always fits by its queue places, so
        # light sat idle while runs queued behind std's busy root runners.
        def idle(counts: Mapping[str, int], added_jobs: int, held: int) -> int:
            return counts["capacity"] - counts["running"] - counts["queued"] - held - added_jobs

        now = [label for label in fits
               if idle(load[label], added[label] * REPLAYED_RUN_JOBS, taken_now.get(label, 0)) >= jobs
               and (label not in roots or root_demand(root_jobs, label) <= 0
                    or idle(roots[label], added[label], root_taken_now.get(label, 0))
                    >= root_demand(root_jobs, label))]
        fits = now or fits
    if split and not fits and rooms and max(room.room for room in rooms.values()) >= 1:
        # A pool with a root runner free first, when the run needs one.
        fits = [max(rooms, key=lambda label: (not root_demand(root_jobs, label)
                                              or rooms[label].root_room is None
                                              or rooms[label].root_room >= 1, rooms[label].room))]
        label = fits[0]
        room = rooms[label]
        if (queue_rounds and best and root_demand(root_jobs, label) > 0 and room.root_room is not None
                and room.root_room < 1):
            # No root runner within the queue bound: admission, and so every job after it, would take
            # the retry runner however long Blacksmith's queue is. On 2026-09-28 from 07:00 to 10:30Z
            # 79 first-attempt admissions took Blacksmith (one at an expected 58 minutes); they waited
            # 16 minutes on average there, while the root runners' queue drained with a p90 of 11.
            # Admission queues for a root runner
            # instead when its expected wait there is the shorter and ends half a job before the rescue's
            # budget for the rounds (QUEUE_ROUND_MINUTES each), which would move it to Blacksmith's tail:
            # a mini's admission runs past the 10 minutes a round is priced at (median 638 s), and runs
            # 3 to 10 minutes old are missing from the live root count.
            root_wait = expected_wait(label, roots[label], added[label] + root_taken_now.get(label, 0) + 1)
            if root_wait < waits[best] and root_wait + job_minutes(label) / 2 <= queue_rounds * QUEUE_ROUND_MINUTES:
                rooms[label] = dataclasses.replace(room, root_room=1, root_wait=root_wait,
                                                   admission_blacksmith_wait=waits[best])
    for label in usable:
        if label in fits:
            return rooms[label]
        if not queue_rounds and not persistent(label) and \
                effective_queue(load[label], added.get(label, 0) + 1) <= max_queued:
            return Pick(label, "free")
    if queue_rounds and best:
        return Pick(best, "wait", blacksmith_wait=waits[best])
    fallback = blacksmith or list(usable)
    queued = {label: effective_queue(load[label], added.get(label, 0) + 1) for label in fallback}
    return Pick(min(fallback, key=lambda label: rounds(load[label], queued[label])), "fallback")


def rounds(counts: Mapping[str, int], queued: int) -> float:
    """How many job lengths a job queued there waits, a cold pool one more."""
    return queued / max(1, counts.get("capacity", POOL_CAPACITY)) + \
        (COLD_ROUNDS if counts.get("cold") else 0)


def decide(
    snapshot: Mapping[str, Any] | None,
    limits: Settings,
    *,
    now: dt.datetime,
    xcode_pins: Mapping[str, str],
    routed_since: int = 0,
    owned_since: Mapping[str, int] | None = None,
    ephemeral_since: int = 0,
    auto_xcode: bool = False,
    placed: Mapping[str, int] | None = None,
    choose_from: Sequence[str] | None = None,
    owned_slots: Mapping[str, int] | None = None,
    jobs: int = MAX_RUN_JOBS,
    split: bool = False,
    root_jobs: int | Mapping[str, int] = 0,
    owned_now: Mapping[str, int] | None = None,
    root_since: Mapping[str, int] | None = None,
    root_now: Mapping[str, int] | None = None,
) -> Choice:
    """The preference rule over a janitor snapshot. Uncertainty keeps today's route.

    `routed_since` runs were created after the snapshot and each already took
    a pool by this rule; they are replayed first. `placed` counts runs created
    since the snapshot whose pool is already known (an E2E run naming a
    Blacksmith pool; e2e_runner_pool passes owned ones as `owned_since`), one
    job each. `auto_xcode` (a fork run, which has no pins) lets every pool
    fall back to each job selecting its pool's newest SDK 26 Xcode.
    `choose_from` limits the final pick to some pools of the order (E2E stays
    on macOS 26) while the replay still spreads over the whole order. `jobs`
    is this run's peak machine count, which an owned pool must hold.
    Replayed runs are placed as if they needed one machine (so any that could
    have taken an owned pool is assumed to) and charged REPLAYED_RUN_JOBS there.
    `owned_since` is what runs since the snapshot took on each owned pool, by
    their markers (their peaks), and `ephemeral_since` counts runs whose pick
    finished off the owned pools; those are replayed over the Blacksmith
    pools only.
    `split` lets this run take part of an owned pool (pick(), place()).
    `root_jobs` is this run's peak on root runners, which an owned pool with
    a root count must have free too. Its root runners are charged one per
    replayed run (its admission), and `root_since` (`root_now` now) for the
    runs in `owned_since`: the root runners they hold (choose()), None for
    their whole peaks (`owned_since`, `owned_now`).
    `owned_now` is what the runs in `owned_since` hold now
    (Routed.owned_now); None means their peaks.
    """
    if not isinstance(snapshot, Mapping) or not isinstance(snapshot.get("pools"), Mapping):
        return Choice("", "", "no readable pool snapshot")
    age = snapshot_age_minutes(snapshot, now)
    if age is None or age < -5 or age > MAX_SNAPSHOT_MINUTES:
        return Choice("", "", f"pool snapshot is stale or undated (age {age if age is None else round(age)} min)")
    try:
        load = {label: pool(snapshot, label, owned_slots) for label in limits.order}
        roots = {label: pool(snapshot, root_label(label), owned_slots) for label in limits.order
                 if root_label(label) and root_label(label) in (owned_slots or {})}
    except (TypeError, ValueError, AttributeError):
        return Choice("", "", "malformed pool snapshot")

    def xcode(label: str) -> str | None:
        variable = POOLS.get(label, "")
        if not variable or auto_xcode:
            return ""
        return (xcode_pins.get(variable) or "").strip() or None

    def counted(label: str) -> bool:
        """An owned pool places runs only with a machine free by its slot count or live."""
        return not persistent(label) or load[label]["capacity"] > 0

    usable = [label for label in limits.order
              if load[label]["reserved_queued"] == 0 and xcode(label) is not None and counted(label)]
    if not usable:
        return Choice("", "", "every pool in the order is reserved, has no Xcode pin, or is an owned pool "
                              "without slots")
    candidates = [label for label in usable if choose_from is None or label in choose_from]
    if not candidates:
        return Choice("", "", "every pool this run may take is reserved or has no Xcode pin")
    skipped = [label for label in limits.order if label not in usable]
    note = f"; skipped {', '.join(skipped)} (reserved, no Xcode pin, or owned without slots)" if skipped else ""
    added = {label: max(0, int((placed or {}).get(label) or 0)) for label in usable}
    # Runs since the snapshot that took an owned pool, by their markers: their
    # peak, and what they hold now (young_charge()).
    taken = {label: max(0, int((owned_since or {}).get(label) or 0)) for label in usable if persistent(label)}
    held = taken if owned_now is None else {
        label: max(0, int(owned_now.get(label) or 0)) for label in usable if persistent(label)}
    root_taken = taken if root_since is None else {
        label: max(0, int(root_since.get(label) or 0)) for label in usable if persistent(label)}
    root_held_now = held if root_now is None else {
        label: max(0, int(root_now.get(label) or 0)) for label in usable if persistent(label)}
    ephemeral = [label for label in usable if not persistent(label)]
    queue_rounds = limits.queue_rounds
    for _ in range(max(0, ephemeral_since) if ephemeral else 0):
        added[pick(load, added, ephemeral, limits.max_queued, jobs=1, queue_rounds=queue_rounds).label] += 1
    # With a root count, a replayed run needs one root runner (its admission), as a
    # real run does: pick() prefers the pool it starts on now, and std's idle side
    # runners alone would charge it to std while the run itself took light.
    for _ in range(max(0, routed_since)):
        added[pick(load, added, usable, limits.max_queued, jobs=1, roots=roots, root_jobs=1,
                   queue_rounds=queue_rounds, taken=taken, taken_now=held,
                   compared_jobs=REPLAYED_RUN_JOBS, root_taken=root_taken,
                   root_taken_now=root_held_now).label] += 1
    chosen = pick(load, added, candidates, limits.max_queued, jobs, split=split, roots=roots,
                  root_jobs=root_jobs, queue_rounds=queue_rounds, taken=taken, taken_now=held,
                  root_taken=root_taken, root_taken_now=root_held_now)
    label = chosen.label
    if persistent(label) and chosen.how != "owned":
        return Choice("", "", "every owned pool this run may take is busy, and no other pool is in the order")
    replayed = sum(added.values())
    replay = f" after replaying {replayed} newer run(s)" if replayed else ""
    if any(taken.values()):
        replay += " and counting " + ", ".join(f"{count} machine(s) newer runs took on {pool_label}"
                                               for pool_label, count in taken.items() if count)
    if chosen.how == "owned":

        def idle(counts: Mapping[str, int], added_jobs: int, peaks: Mapping[str, int],
                 now_held: Mapping[str, int]) -> int:
            """Free now: machines less running, queued and what newer runs hold (peaks with rounds 0)."""
            if not queue_rounds:
                return owned_room(label, counts, added_jobs, peaks.get(label, 0), 0, 0, 0)
            return counts["capacity"] - counts["running"] - counts["queued"] - now_held.get(label, 0) - added_jobs

        # Clamped for the text: an oversubscribed label has 0 free, not a negative count.
        free_now = max(0, idle(load[label], added[label] * REPLAYED_RUN_JOBS, taken, held))
        places = max(0, chosen.room) - free_now
        machines = f"{free_now} of {load[label]['capacity']} owned machines free"
        if places > 0:
            machines += f" and {places} queue places within {chosen.limit:g} min"
        if chosen.blacksmith_wait is not None:
            machines += f" (Blacksmith's expected wait {chosen.blacksmith_wait:g} min)"
        root, root_now = "", None
        if chosen.root_room is not None:
            root_now = max(0, idle(roots[label], added[label], root_taken, root_held_now))
            root = f"; {root_now} of {roots[label]['capacity']} root runners free"
            if chosen.root_room > root_now:
                root += f" and {chosen.root_room - root_now} queue places"
            needed_roots = root_demand(root_jobs, label)
            root += f", it needs {needed_roots}"
            if chosen.root_wait is not None:
                root += (f"; admission queues for a root runner, about {chosen.root_wait:.0f} min against "
                         f"{chosen.admission_blacksmith_wait:.0f} min on Blacksmith")
        needed_roots = root_demand(root_jobs, label)
        whole = chosen.room >= jobs and (chosen.root_room is None or chosen.root_room >= needed_roots)
        earlier = [other for other in candidates[:candidates.index(label)] if persistent(other)]
        starts_now = free_now >= jobs and (root_now is None or needed_roots <= 0 or root_now >= needed_roots)
        if whole and earlier and queue_rounds and starts_now:
            why = (f"first owned pool free for this run now ({machines}, this run needs {jobs}{root}; "
                   f"{', '.join(earlier)} not free now){replay}")
        elif whole:
            why = f"first pool in order with headroom ({machines}, this run needs {jobs}{root}){replay}"
        else:
            why = (f"owned pool with the most room ({machines}, this run needs {jobs}{root}): "
                   f"the jobs that fit run there, the rest on the retry runner{replay}")
    elif chosen.how == "wait":
        why = f"least expected wait ({chosen.blacksmith_wait:g} min, from the jobs queued and running now){replay}"
        if cold(label):
            why += f", counting {COLD_ROUNDS} more round for a pool with no seed for its Xcode"
    elif chosen.how == "free":
        why = f"first pool in order with a free machine{replay}" if not limits.max_queued else \
              f"first pool in order with headroom (<= {limits.max_queued} queued){replay}"
    elif len(candidates) == 1:
        why = f"the only pool this run may take{replay}"
    else:
        why = f"every pool is full{replay}; shortest queue in rounds"
        waits = {pool_label: expected_wait(pool_label, load[pool_label], added.get(pool_label, 0) + 1)
                 for pool_label in candidates}
        # Name the extra round only where it counted: the winner is cold, or
        # a cold pool had a shorter queue than the winner and lost for it.
        if cold(label) or any(cold(pool_label) and waits[pool_label] < waits[label] for pool_label in candidates):
            why += f", counting {COLD_ROUNDS} more for a pool with no seed for its Xcode"
    if limits.stale:
        note += f"; dropped {', '.join(limits.stale)} (not the lane's Xcode pin)"
    retry = ""
    if persistent(label):
        # A re-run of failed jobs keeps this run's outputs, so it needs a pool
        # named now: the Blacksmith pool this rule would take on the lane's
        # own Xcode, which is also the Xcode the owned label names.
        lane = [pool_label for pool_label in usable if not persistent(pool_label) and not POOLS.get(pool_label)]
        retry = pick(load, added, lane, limits.max_queued, queue_rounds=queue_rounds).label if lane else DEFAULT_RUNNER
    if not persistent(label):
        return Choice(label, xcode(label) or "", why + note, retry, 0)
    budget = max(0, min(chosen.room, jobs))
    if chosen.root_room is not None:
        return Choice(label, xcode(label) or "", why + note, retry, budget,
                      root_runner=root_label(label), root_budget=max(0, chosen.root_room))
    return Choice(label, xcode(label) or "", why + note, retry, budget)


def choose(
    *,
    event: str,
    repo: str,
    head_repo: str,
    default_runner: str,
    overflow: str | None,
    order: str | None,
    max_queued: str | None,
    xcode_pins: Mapping[str, str],
    owned: str | None = None,
    owned_slots: str | None = None,
    jobs: int = MAX_RUN_JOBS,
    split: str | None = None,
    root_jobs: int | Mapping[str, int] = 0,
    triggering_actor: str | None = None,
    fetch: Callable[[], Mapping[str, Any] | None],
    count_routed: Callable[[str], "int | Routed"] = lambda since: 0,
    now: dt.datetime,
    run_attempt: int = 1,
    live_owned: Mapping[str, int] | None = None,
    live_online: Mapping[str, int] | None = None,
    queue_rounds: str | None = None,
    ref: str = "",
) -> tuple[Choice, Mapping[str, Any] | None]:
    """The pool for this run and the snapshot it was read from (None when none was read).

    Main's full-suite dispatch (`workflow_dispatch` on MAIN_REF) may take an
    owned pool only, placed like a pull request; anything else keeps its route.

    `queue_rounds` is CI_PR_POOL_QUEUE_ROUNDS as settings() reads it; a fork
    run reads the janitor's copy instead.

    A newer run that took an owned pool whose gui label has a count in
    `owned_slots` holds one of its root runners, its admission: its gui-token
    jobs take the gui label (gui_runner(), root_held()) and its side lanes
    hold none. On a pool without one it may hold its whole marker peak there,
    which a marker does not split, so that is its root charge.
    """
    main = event == "workflow_dispatch" and ref == MAIN_REF
    if event != "pull_request" and not main:
        return Choice("", "", f"{event or 'unknown'} event on {ref or 'an unknown ref'}; "
                              "not a pull request or main's full-suite dispatch"), None
    if main:
        if (owned or "").strip() != "1":
            return Choice("", "", f"main's full-suite dispatch takes only an owned pool, and {OWNED_VARIABLE} "
                                  "is not 1"), None
        if run_attempt > 1:
            return Choice("", "", f"retry attempt {run_attempt} of main's full-suite dispatch; "
                                  "it keeps its own route"), None
        # Main's own code: the same repository by definition.
        head_repo = repo
    if not head_repo:
        return Choice("", "", "pull request head repository unknown"), None
    fork = head_repo != repo
    if not fork:
        if (default_runner or "").strip() != DEFAULT_RUNNER:
            return Choice("", "", f"MACOS_RUNNER_PR is {default_runner or 'unset'}, not {DEFAULT_RUNNER}"), None
        limits = settings(overflow, order, max_queued, owned, xcode_pins.get(PR_XCODE_VARIABLE), queue_rounds)
        if limits is None:
            return Choice("", "", f"{OVERFLOW_VARIABLE} is 0, or {ORDER_VARIABLE}/{MAX_QUEUED_VARIABLE}/"
                                  f"{QUEUE_ROUNDS_VARIABLE} is invalid"), None
    unreadable = ""
    try:
        snapshot = fetch()
    except Exception as error:  # noqa: BLE001 - every failure keeps the default, or the live runners decide
        snapshot, unreadable = None, f"could not read the pool snapshot ({error})"
    if fork:
        if unreadable:
            return Choice("", "", unreadable), None
        # No repository variables reach a fork run; the janitor copied them.
        copied = snapshot.get("settings") if isinstance(snapshot, Mapping) else None
        if not isinstance(copied, Mapping):
            return Choice("", "", "fork head; the snapshot carries no settings"), snapshot
        if str(copied.get("lane") or "").strip() != DEFAULT_RUNNER:
            return Choice("", "", f"fork head; the lane is {copied.get('lane') or 'unset'}, "
                                  f"not {DEFAULT_RUNNER}"), snapshot
        copied_rounds = copied.get("queue_rounds")
        limits = settings(copied.get("overflow"), copied.get("order"), copied.get("max_queued"),
                          queue_rounds="" if copied_rounds is None else str(copied_rounds))
        if limits is None:
            return Choice("", "", f"fork head; {OVERFLOW_VARIABLE} is 0, or the copied settings "
                                  "are invalid"), snapshot
        # Fork code runs only on ephemeral Blacksmith machines, never on a
        # persistent pool (owned Macs) that may join POOLS later.
        limits = dataclasses.replace(limits, order=tuple(
            label for label in limits.order if label.startswith(EPHEMERAL_PREFIX)))
        if not limits.order:
            return Choice("", "", "fork head; no ephemeral pool in the order"), snapshot
    retry = run_attempt > 1
    if retry:
        host_fault = host_fault_retry(run_attempt, triggering_actor)
        # A retry does not queue (rounds 0): the owned pools only with its peak
        # free now, Blacksmith rolling over at a full pool. The bot's re-run
        # past LAST_OWNED_ATTEMPT takes no owned pool.
        limits = dataclasses.replace(limits, queue_rounds=0, order=tuple(
            label for label in limits.order if not persistent(label) or not host_fault))
        if not limits.order:
            return Choice("", "", f"retry attempt {run_attempt}; no ephemeral pool in the order"), snapshot
    live = live_owned is not None and not fork
    # Attempt 1 with the owned runners read live does not need the janitor:
    # a failed download (an HTTP 503 from artifact storage) or a stale
    # snapshot leaves the owned pools to the live runners and Blacksmith's
    # queues unknown, instead of skipping the fleet (2026-09-25: 2.8k
    # Blacksmith job-min on a stale snapshot, 0.6k on a 503).
    live_only = ""
    if live and not retry:
        live_only = unreadable or snapshot_problem(snapshot, now)
        if live_only:
            # A stale snapshot's warm keys still name kept builds (warm affinity).
            warm = snapshot.get("warm") if isinstance(snapshot, Mapping) else None
            snapshot, unreadable = {"generated_at": iso(now), "pools": {}, "source": "live", "warm": warm}, ""
    if unreadable:
        return Choice("", "", unreadable), snapshot
    if not isinstance(snapshot, Mapping) or not snapshot.get("generated_at"):
        return Choice("", "", "no readable pool snapshot"), snapshot
    if live_only:
        # The live window below counts the runs that matter.
        routed = Routed()
    else:
        try:
            routed = count_routed(str(snapshot["generated_at"]))
        except Exception as error:  # noqa: BLE001 - every failure keeps the default
            return Choice("", "", f"could not count runs since the snapshot ({error})"), snapshot
    if not isinstance(routed, Routed):
        routed = Routed(unknown=int(routed))
    owned_capacity = {} if fork else slots(owned_slots, xcode_pins.get(PR_XCODE_VARIABLE))
    if live:
        # The idle runners replace the slot counts and the snapshot's owned
        # counts. Runs of the last DEFAULT_JOB_MINUTES that took an owned pool
        # count their peaks toward the queue bound (owned_room()): their
        # later jobs are on the way, and nothing else here sees them coming. Only
        # those of the last LIVE_WINDOW_MINUTES hold machines toward the wait;
        # older ones' jobs show on the runners. The rest of the snapshot
        # window counts on Blacksmith.
        try:
            recent = count_routed(iso(now - dt.timedelta(minutes=DEFAULT_JOB_MINUTES)))
        except Exception as error:  # noqa: BLE001 - every failure keeps the default
            return Choice("", "", f"could not count recent runs ({error})"), snapshot
        if not isinstance(recent, Routed):
            recent = Routed(unknown=int(recent))
        before = routed
        # Replayed: only the unknown runs of the live window; older ones'
        # jobs are on the runners already.
        unknown = recent.unknown if recent.live_unknown is None else recent.live_unknown
        held_now = recent.owned_now if recent.live_now is None else recent.live_now
        # The bound: each run's peak less what the runs past the live window
        # already hold, which the runners count busy.
        on_runners = {label: max(0, (recent.owned_now or recent.owned).get(label, 0) - held_now.get(label, 0))
                      for label in recent.owned} if recent.live_now is not None else {}
        routed = Routed(unknown=unknown,
                        owned={label: max(0, peak - on_runners.get(label, 0)) for label, peak in recent.owned.items()},
                        owned_now=held_now,
                        owned_runs=recent.runs() if recent.live_runs is None else recent.live_runs,
                        ephemeral=routed.ephemeral + max(0, routed.unknown - unknown))
        recent = routed
        # Runs since the snapshot but before the live window: their owned jobs
        # are running (so busy below) or still queued, which the runners API
        # cannot show. One job each (admission) may still wait where no
        # runner is idle; their later jobs are not charged (live_pools()).
        older = {label: max(0, count - recent.runs().get(label, 0)) for label, count in before.runs().items()}
        snapshot, owned_capacity = live_pools(snapshot, live_owned or {}, owned_capacity, older, live_online,
                                              snapshot_age_minutes(snapshot, now))
    # On a pool with gui runners each newer run holds one root runner (its
    # admission), not its whole peak: charging the peak left 0 of 15 root
    # runners for a run while 3 newer runs held 3 (cmux run 36371179217,
    # 2026-09-28). With the runners read live, the runs counted are the live
    # window's; older runs' admissions show busy on the runners, or queued
    # through `older` (live_pools()).
    gui_slots = {} if fork else slots(owned_slots, xcode_pins.get(PR_XCODE_VARIABLE))
    runs = routed.runs()

    def root_charge(machines: Mapping[str, int]) -> dict[str, int]:
        return {label: runs.get(label, 0) if gui_slots.get(gui_label(label), 0) > 0 else count
                for label, count in machines.items()}

    root_since = root_charge(routed.owned)
    root_now = root_charge(routed.owned if routed.owned_now is None else routed.owned_now)
    choice = decide(snapshot, limits, now=now, xcode_pins={} if fork else xcode_pins,
                    routed_since=routed.unknown, owned_since=routed.owned, ephemeral_since=routed.ephemeral,
                    auto_xcode=fork, owned_slots=owned_capacity, jobs=jobs,
                    split=(split or "").strip() == "1",
                    root_jobs=root_jobs, owned_now=routed.owned_now,
                    root_since=root_since, root_now=root_now,
                    # Main only ever takes an owned pool; the replay still
                    # spreads newer runs over the whole order.
                    choose_from=tuple(label for label in limits.order if persistent(label)) if main else None)
    if (main and limits.queue_rounds and persistent(choice.runner)
            and (choice.owned_budget < jobs or choice.root_runner and choice.root_budget < jobs)
            # Only a pool that holds the whole run at once: on a small one the
            # excess would wait rounds past the rescue's budget.
            and owned_capacity.get(choice.runner, 0) >= jobs
            and (not choice.root_runner or owned_capacity.get(choice.root_runner, 0) >= jobs)):
        # Main queues its whole run on the owned pool instead of splitting:
        # the jobs that did not fit took the retry runner and waited behind
        # every overflowed pull request there (run 36402943637, 2026-09-28:
        # five jobs queued over an hour behind 76 others on 3 running
        # machines), so main gave no verdict. The owned queue drains in
        # rounds, and the rescue still bounds the wait. With the rounds at 0
        # (no queueing) it splits as before.
        choice = dataclasses.replace(
            # A root budget of `jobs` holds every job whether or not the pool
            # has gui runners (root_held() never exceeds the machines held).
            choice, owned_budget=jobs, root_budget=max(choice.root_budget, jobs),
            reason=choice.reason.replace("the jobs that fit run there, the rest on the retry runner",
                                         "the whole run queues there"))
    if main and not persistent(choice.runner):
        # A Blacksmith pick would move main off MACOS_RUNNER_PR; keep its route.
            choice = Choice("", "", f"main's full-suite dispatch: no owned pool fits its whole run "
                                f"({choice.reason})")
    if live_only and not persistent(choice.runner):
        # Blacksmith's queues are unknown: overflow keeps every job's default
        # route, as it did before the live runners could decide.
        choice = Choice("", "", f"{live_only}; no owned pool has room ({choice.reason})")
    if live and persistent(choice.runner):
        choice = dataclasses.replace(choice, reason=f"{choice.reason}; owned machines read live from the runners API")
    if live_only and choice.runner:
        choice = dataclasses.replace(choice, reason=f"{choice.reason}; no janitor snapshot ({live_only}), so "
                                                    "Blacksmith's queues are unknown")
    if fork and choice.runner:
        choice = dataclasses.replace(choice, reason=f"fork head; {choice.reason}")
    if retry and choice.runner:
        choice = dataclasses.replace(choice, reason=f"retry attempt {run_attempt}; {choice.reason}")
    if main and choice.runner:
        choice = dataclasses.replace(choice, reason=f"main's full-suite dispatch; {choice.reason}")
    return choice, snapshot


def main_dispatch(run: Mapping[str, Any]) -> bool:
    """A CI run of main's full-suite dispatch (ci-main-full-suite.yml)."""
    return run.get("event") == "workflow_dispatch" and run.get("head_branch") == MAIN_BRANCH


def routed_run(run: Mapping[str, Any]) -> bool:
    """A CI run this picker routes: a pull request, or main's full-suite dispatch."""
    return run.get("event") == "pull_request" or main_dispatch(run)


def may_hold_owned_pool(run: Mapping[str, Any]) -> bool:
    """A same-repository pull request run (or main's dispatch) can take an owned pool on attempt 1 or 2, and a
    person's re-run of a pull request on any attempt; the bot's later attempts (host_fault_retry()) cannot.

    The same rule as
    queue_janitor.may_hold_owned_pool: a fork runs its own ci.yml and could
    upload any marker, so its markers are never read.
    """
    attempt = int(run.get("run_attempt") or 1)
    actor = str((run.get("triggering_actor") or {}).get("login") or "")
    code_retry = run.get("event") == "pull_request" and not host_fault_retry(attempt, actor)
    if attempt > LAST_OWNED_ATTEMPT and not code_retry:
        return False
    head, base = (run.get("head_repository") or {}).get("id"), (run.get("repository") or {}).get("id")
    return head is not None and head == base


def run_marker(artifacts: Sequence[Any], run: Mapping[str, Any]) -> tuple[str, int] | None:
    """The owned pool and peak a run's `macos-pool-persistent-...` marker names, or None.

    The newest marker up to the run's attempt: a re-run of failed jobs does not re-run the picker, so it
    holds the pool of the attempt that last picked (a person's re-run goes back to it).
    """
    best: tuple[int, str, int] | None = None
    for artifact in artifacts:
        match = OWNED_MARKER.fullmatch(str((artifact or {}).get("name") or "")) if isinstance(artifact, Mapping) else None
        if (match and not artifact.get("expired") and int(match["run"]) == run.get("id")
                and int(match["attempt"]) <= int(run.get("run_attempt") or 1) and persistent(match["pool"])
                and (best is None or int(match["attempt"]) > best[0])):
            best = int(match["attempt"]), match["pool"], min(int(match["jobs"]), MAX_RUN_JOBS)
    return (best[1], best[2]) if best else None


def count_in_flight(runs: Sequence[Mapping[str, Any]], *, exclude_run_id: int | None) -> int:
    return sum(1 for run in runs if run.get("id") != exclude_run_id and run.get("status") != "completed")


def trusted_snapshot_artifact(artifact: Mapping[str, Any], branch: str) -> bool:
    """Uploaded by a run on `branch` of this repository itself, not a fork or another branch."""
    run = artifact.get("workflow_run") or {}
    return (
        not artifact.get("expired")
        and run.get("head_branch") == branch
        and run.get("repository_id") is not None
        and run.get("head_repository_id") == run.get("repository_id")
    )


def newest_snapshot_artifact(artifacts: Sequence[Any], *, now: dt.datetime,
                             branch: str = SNAPSHOT_BRANCH) -> Mapping[str, Any] | None:
    """The newest trusted snapshot artifact young enough to read, or None."""
    trusted = [artifact for artifact in artifacts
               if isinstance(artifact, Mapping) and trusted_snapshot_artifact(artifact, branch)]
    if not trusted:
        return None
    newest = max(trusted, key=lambda artifact: str(artifact.get("created_at") or ""))
    created = parse_time(newest.get("created_at"))
    if created is None or (now - created).total_seconds() / 60 > MAX_SNAPSHOT_MINUTES:
        return None
    return newest


# The kept snapshot's directory under RUNNER_TEMP (the workflows carry it between jobs with actions/cache), and
# the marker beside it that says this job read the API, so the workflow saves a new cache entry only then.
KEPT_SNAPSHOT_DIR = "cmux-pool-snapshot"
SNAPSHOT_FETCHED_MARKER = "cmux-pool-snapshot.fetched"
# A shared copy is reused for less than this long after it was read from the API: the janitor publishes every few
# minutes, so by then the artifact list may hold a newer one. The snapshot itself may be older (the artifact read
# accepts up to MAX_SNAPSHOT_MINUTES), and snapshot_problem() still applies to the copy.
KEPT_SNAPSHOT_MAX_MINUTES = 5


def kept_snapshot_path(branch: str) -> Path | None:
    """Where this job keeps the snapshot it read (RUNNER_TEMP/KEPT_SNAPSHOT_DIR), or None outside Actions.

    While the runner census is stale, every placement step reads the janitor's artifact (a list and a download,
    two calls from the job's GITHUB_TOKEN, the REST hour the promote gates share). A later step of the same job,
    or a later job that restored the directory from the Actions cache (no REST call), reuses it for less than
    KEPT_SNAPSHOT_MAX_MINUTES after it was read (tests/test_ci_pool_snapshot_job_cache.py). The file holds
    {"fetched_at": ..., "snapshot": ...}."""
    temp = os.environ.get("RUNNER_TEMP", "").strip()
    if not temp:
        return None
    return Path(temp) / KEPT_SNAPSHOT_DIR / f"{re.sub(r'[^A-Za-z0-9._-]', '_', branch)}.json"


@dataclasses.dataclass
class RetryBudget:
    """Retries left to the clients that share it: one for a whole step, not one per client or read."""
    left: int = 1
    _lock: threading.Lock = dataclasses.field(default_factory=threading.Lock, init=False, repr=False, compare=False)

    def consume(self) -> bool:
        with self._lock:
            if self.left > 0:
                self.left -= 1
                return True
            return False


# Repository variables arrive through trusted workflow context, without a token or
# a request per picker. The publisher lives in HQ's fleet observation tools.
RUNNER_STATE_SCHEMA = "runner-state/v1"
RUNNER_STATE_MAX_AGE_SECONDS = 5 * 60
RUNNER_STATE_CLOCK_SKEW_SECONDS = 5
RUNNER_STATE_MAX_BYTES = 2 * 1024 * 1024

# The optional queue snapshot is copied into the runner census by the trusted
# publisher.  Keep this envelope deliberately narrow: the picker needs the
# janitor's aggregate counts, but never needs artifact URLs, tokens, or
# workflow payloads from the source API.
QUEUE_SNAPSHOT_ARTIFACT_KEYS = frozenset({"id", "name", "expired", "created_at", "workflow_run"})
QUEUE_SNAPSHOT_RUN_KEYS = frozenset({"id", "head_branch", "repository_id", "head_repository_id"})
QUEUE_SNAPSHOT_MAX_FUTURE_SECONDS = 5


# An approved group too large for rows (cmux-fleet-linux: about 3,676 registrations on 2026-11-21, over the
# 2,000-row cap and the 48 KiB variable) is published as `runner_group_tallies`: for each exact (os, labels) set,
# how many runners are idle, busy and offline. Placement reads only those fields of such a runner. The required
# mini group stays rows, since placement uses each mini's runner names (tests/test_ci_runner_census_tallies.py).
RUNNER_TALLY_KEYS = frozenset({"os", "labels", "idle", "busy", "offline"})
RUNNER_TALLY_MAX_SETS = 200
RUNNER_TALLY_MAX_LABELS = 64
RUNNER_TALLY_MAX_RUNNERS = 20_000


def runner_tallies_problem(tallies: Any) -> str:
    """Why a document's runner_group_tallies is unusable, or "" (an absent value is usable: no tallies)."""
    if tallies is None:
        return ""
    if not isinstance(tallies, dict):
        return "tallies are not an object"
    for group, sets in tallies.items():
        if group not in APPROVED_RUNNER_GROUPS or group == RUNNER_GROUP:
            return f"no tallies for group {group!r}"
        if not isinstance(sets, list) or len(sets) > RUNNER_TALLY_MAX_SETS:
            return f"{group}: tallies are not a bounded list"
        seen: set[tuple[str, frozenset[str]]] = set()
        total = 0
        for entry in sets:
            if not isinstance(entry, dict) or set(entry) != RUNNER_TALLY_KEYS:
                return f"{group}: a tally has other fields"
            labels = entry["labels"]
            if (not isinstance(entry["os"], str) or not entry["os"] or not isinstance(labels, list)
                    or not labels or len(labels) > RUNNER_TALLY_MAX_LABELS
                    or not all(isinstance(label, str) and label for label in labels)
                    or len(set(labels)) != len(labels)):
                return f"{group}: a tally's os or labels are malformed"
            identity = (entry["os"], frozenset(labels))
            if identity in seen:
                return f"{group}: a label set is tallied twice"
            seen.add(identity)
            counts = [entry[key] for key in ("idle", "busy", "offline")]
            if any(type(count) is not int or count < 0 for count in counts):
                return f"{group}: a tally count is not a whole number"
            total += sum(counts)
        if total > RUNNER_TALLY_MAX_RUNNERS:
            return f"{group}: more than {RUNNER_TALLY_MAX_RUNNERS} runners tallied"
    return ""


def census_runners(document: Mapping[str, Any]) -> list[Mapping[str, Any]]:
    """Every runner of a validated census as registration rows: the listed ones, then each tallied group's.

    A group with tallies is read from its tallies only; rows it also carries are for older readers. A tallied
    runner has a name unique in the document and never a mini's (runner_member() is ""), and id 0 (no
    registration to name)."""
    tallies = document.get("runner_group_tallies") or {}
    rows: list[Mapping[str, Any]] = [*document["repository_runners"]]
    for group, runners in document["runner_groups"].items():
        if group not in tallies:
            rows.extend(runners)
    for group, sets in tallies.items():
        for index, entry in enumerate(sets):
            labels = [{"name": label} for label in entry["labels"]]
            states = (("online", False, entry["idle"]), ("online", True, entry["busy"]),
                      ("offline", False, entry["offline"]))
            serial = 0
            for status, busy, count in states:
                for _ in range(count):
                    serial += 1
                    rows.append({"id": 0, "name": f"{group}-tally-{index}-{serial}", "os": entry["os"],
                                 "status": status, "busy": busy, "labels": labels})
    return rows


def runner_state(repository: str, *, raw: str | None = None,
                 now: dt.datetime | None = None,
                 max_age_seconds: float = RUNNER_STATE_MAX_AGE_SECONDS) -> Mapping[str, Any] | None:
    """A complete, fresh registration census, or None to retain the live API path.

    The variable contains gzip/base64 JSON. Never accept desired manifest labels,
    arbitrary scopes, partial pages or a timestamp refreshed after a source error.
    A workflow's input is not a document source: callers use repository context.
    """
    return _runner_state_document(repository, raw=raw, now=now, max_age_seconds=max_age_seconds)


def _runner_state_document(repository: str, *, max_age_seconds: float,
                           raw: str | None = None,
                           now: dt.datetime | None = None) -> Mapping[str, Any] | None:
    """Validate the shared envelope; each consumer retains its own source expiry."""
    raw = os.environ.get("CI_RUNNER_STATE", "") if raw is None else raw
    if not raw or len(raw) > 48 * 1024 or repository != "manaflow-ai/cmux":
        return None
    try:
        compressed = base64.b64decode(raw, validate=True)
        with gzip.GzipFile(fileobj=io.BytesIO(compressed)) as source:
            body = source.read(RUNNER_STATE_MAX_BYTES + 1)
        if len(body) > RUNNER_STATE_MAX_BYTES:
            return None
        doc = json.loads(body)
        if (not isinstance(doc, dict) or doc.get("schema") != RUNNER_STATE_SCHEMA
                or doc.get("repository") != repository or doc.get("complete") is not True):
            return None
        generated = parse_time(str(doc.get("generated_at") or ""))
        clock = now or dt.datetime.now(dt.timezone.utc)
        if (generated is None or generated.tzinfo is None
                or not -RUNNER_STATE_CLOCK_SKEW_SECONDS <= (clock - generated).total_seconds() <= max_age_seconds):
            return None
        groups = doc.get("runner_groups")
        if (not isinstance(groups, dict) or RUNNER_GROUP not in groups
                or any(name not in APPROVED_RUNNER_GROUPS for name in groups)):
            return None
        lists = [doc.get("repository_runners"), *groups.values()]
        ids: set[int] = set()
        for runners in lists:
            if not isinstance(runners, list) or len(runners) > 2000:
                return None
            for runner in runners:
                if (not isinstance(runner, dict) or type(runner.get("id")) is not int
                        or runner["id"] <= 0 or not isinstance(runner.get("name"), str)
                        or not runner["name"] or runner.get("status") not in ("online", "offline")
                        or not isinstance(runner.get("os"), str) or not runner["os"]
                        or type(runner.get("busy")) is not bool
                        or not isinstance(runner.get("labels"), list)
                        or not all(isinstance(label, dict) and isinstance(label.get("name"), str)
                                   and label["name"] for label in runner["labels"])):
                    return None
                if runner["id"] in ids:
                    return None
                ids.add(runner["id"])
        counts = doc.get("scale_sets", {})
        if (not isinstance(counts, dict) or any(not isinstance(label, str)
                or type(count) is not int or count < 0 for label, count in counts.items())):
            return None
        if runner_tallies_problem(doc.get("runner_group_tallies")):
            return None
        return doc
    except (ValueError, TypeError, OSError, EOFError, OverflowError, zlib.error):
        return None


def document_queue_snapshot(document: Mapping[str, Any], *, now: dt.datetime,
                            branch: str) -> Mapping[str, Any] | None:
    """Return a trusted, fresh janitor snapshot embedded in ``document``.

    The queue snapshot is optional.  A bad optional value must leave the
    runner roster usable and cause the caller to use its existing live/API
    snapshot path instead.  Metadata is copied from the artifact API by the
    publisher and is checked again here so a repository variable cannot make a
    fork or an old artifact authoritative.
    """
    envelope = document.get("queue_snapshot")
    if not isinstance(envelope, Mapping) or set(envelope) != {"artifact", "snapshot"}:
        return None
    artifact = envelope.get("artifact")
    snapshot = envelope.get("snapshot")
    if (not isinstance(artifact, Mapping)
            or set(artifact) != QUEUE_SNAPSHOT_ARTIFACT_KEYS
            or not isinstance(snapshot, Mapping)):
        return None
    artifact_id = artifact.get("id")
    if (type(artifact_id) is not int or artifact_id <= 0
            or artifact.get("name") != ARTIFACT_NAME
            or type(artifact.get("expired")) is not bool
            or artifact.get("expired")):
        return None
    run = artifact.get("workflow_run")
    if (not isinstance(run, Mapping) or set(run) != QUEUE_SNAPSHOT_RUN_KEYS
            or any(type(run.get(key)) is not int or run[key] <= 0
                   for key in ("id", "repository_id", "head_repository_id"))
            or not trusted_snapshot_artifact(artifact, branch)):
        return None
    created = parse_time(str(artifact.get("created_at") or ""))
    generated = parse_time(str(snapshot.get("generated_at") or ""))
    if (created is None or generated is None
            or created.tzinfo is None or generated.tzinfo is None):
        return None
    created_age = (now - created).total_seconds()
    if (created_age < -QUEUE_SNAPSHOT_MAX_FUTURE_SECONDS
            or created_age > MAX_SNAPSHOT_MINUTES * 60
            or (now - generated).total_seconds() < -QUEUE_SNAPSHOT_MAX_FUTURE_SECONDS
            or (generated - created).total_seconds() > QUEUE_SNAPSHOT_MAX_FUTURE_SECONDS):
        return None
    if snapshot_problem(snapshot, now):
        return None
    return snapshot


class GitHub:
    def __init__(self, token: str, repo: str, *, retry_cap: float = 0.0,
                 retries: RetryBudget | None = None,
                 deadline: float | None = None) -> None:
        # One retry per budget, not per read: whatever the reads, retrying adds at most one
        # wait (retry_cap) and one request (its 15 s timeout) to what the reads take today.
        # Clients that share a budget (one per token in a step) share that one retry.
        self.retry_cap = retry_cap
        self.retries = retries if retries is not None else RetryBudget(1 if retry_cap > 0 else 0)
        # An optional monotonic deadline lets a caller bound a multi-request
        # census as a whole. Existing callers leave this unset and retain the
        # per-request timeouts below.
        self.deadline = deadline
        self.repo = repo
        # X-RateLimit-Remaining of the last answer, when GitHub sent it (runners() keeps ROUTE_QUOTA_RESERVE).
        self.remaining: int | None = None
        self._lock = threading.Lock()
        self.headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "cmux-ci-pr-runner-pool",
        }

    def _timeout(self, default: float) -> float:
        if self.deadline is None:
            return default
        remaining = self.deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("GitHub request deadline exceeded")
        return min(default, remaining)

    def get(self, path: str) -> Any:
        """GET a path under this repository."""
        return self.get_api(f"/repos/{self.repo}{path}")

    def get_api(self, path: str) -> Any:
        """GET any API path (an org endpoint, for one)."""
        request = urllib.request.Request(f"{API}{path}", headers=self.headers)
        for attempt in (1, 2):
            try:
                # The whole call ends within its bound (the time left, at most 15 s), a peer that drips
                # one byte at a time included (deadline_http). Reuse keep-alive connections via _HTTP_POOL
                # unless tests patch deadline_http.request directly.
                if deadline_http.request is _ORIG_DEADLINE_REQUEST:
                    status, body, headers = _HTTP_POOL.request(request, self._timeout(15), raise_errors=True)
                else:
                    status, body, headers = deadline_http.request(request, self._timeout(15), raise_errors=True)
                github_spend.record(self.headers["Authorization"], headers, status)
                self._note_remaining(headers)
                return json.loads(body)
            except urllib.error.HTTPError as error:
                github_spend.record(self.headers["Authorization"], error.headers, error.code)
                self._note_remaining(error.headers)
                wait = (retry_wait(error, self.retry_cap)
                        if attempt == 1 and self.retry_cap > 0 and self.retries.left > 0 else None)
                if wait is not None and not self.retries.consume():
                    wait = None
                if wait is not None:
                    if self.deadline is not None:
                        remaining = self.deadline - time.monotonic()
                        if remaining <= wait:
                            raise TimeoutError("GitHub request deadline exceeded") from error
                print(f"GitHub refused GET {path.split('?')[0]}: {refusal(error)}"
                      + (f"; retrying once in {wait:.0f} s" if wait is not None else ""), file=sys.stderr)
                if wait is None:
                    raise
                job_deadline.sleep(wait, "GitHub read (rate limit)")
        raise AssertionError("unreachable")

    def _note_remaining(self, headers: Any) -> None:
        try:
            value = (headers or {}).get("X-RateLimit-Remaining")
            if value is not None:
                parsed = int(value)
                with self._lock:
                    self.remaining = parsed
        except (TypeError, ValueError, AttributeError):
            pass

    def _keep_reserve(self) -> None:
        """Stop a live runner read once its token has fewer than ROUTE_QUOTA_RESERVE requests left this hour."""
        if self.remaining is not None and self.remaining < ROUTE_QUOTA_RESERVE:
            raise RateLimited(f"live runner read stopped with {self.remaining} requests left in the token's hour: "
                              f"the last {ROUTE_QUOTA_RESERVE} are kept for the runner census publisher "
                              "(CI_RUNNER_STATE), whose next refresh ends these live reads")

    def snapshot(self, *, now: dt.datetime, branch: str = SNAPSHOT_BRANCH) -> Mapping[str, Any] | None:
        """The newest trusted janitor snapshot, preferring the census document."""
        document = runner_state(self.repo, now=now)
        if document is None:
            # Queued jobs may outlive the roster's five-minute capacity reading.
            # Its queue evidence keeps its own existing expiry and timestamps;
            # the older runner statuses are never handed to a capacity reader.
            document = _runner_state_document(self.repo, now=now,
                                              max_age_seconds=MAX_SNAPSHOT_MINUTES * 60)
        if document is not None:
            embedded = document_queue_snapshot(document, now=now, branch=branch)
            if embedded is not None:
                print("Pool snapshot: trusted repository document (no artifact API requests)", file=sys.stderr)
                return embedded
        kept = kept_snapshot_path(branch)
        if kept is not None:
            try:
                kept_copy = json.loads(kept.read_text())
            except (OSError, ValueError):
                kept_copy = None
            held = kept_copy.get("snapshot") if isinstance(kept_copy, Mapping) else None
            fetched = parse_time(str(kept_copy.get("fetched_at") or "")) if isinstance(kept_copy, Mapping) else None
            fetch_age = (now - fetched).total_seconds() / 60 if fetched is not None and fetched.tzinfo else None
            if (isinstance(held, Mapping) and not snapshot_problem(held, now)
                    and fetch_age is not None and 0 <= fetch_age < KEPT_SNAPSHOT_MAX_MINUTES):
                print("Pool snapshot: shared copy from this job or an earlier one (no artifact API requests)",
                      file=sys.stderr)
                return held
        artifacts = self.get(f"/actions/artifacts?name={ARTIFACT_NAME}&per_page={PAGE_SIZE}").get("artifacts") or []
        newest = newest_snapshot_artifact(artifacts, now=now, branch=branch)
        if newest is None:
            return None
        archive = zipfile.ZipFile(io.BytesIO(self.download(newest)))
        loaded = json.loads(archive.read(SNAPSHOT_FILE))
        if kept is not None and isinstance(loaded, Mapping):
            try:
                kept.parent.mkdir(parents=True, exist_ok=True)
                partial = kept.with_name(f".{kept.name}.{os.getpid()}")
                stamp = now.astimezone(dt.timezone.utc)
                partial.write_text(json.dumps({"fetched_at": stamp.isoformat().replace("+00:00", "Z"),
                                               "snapshot": loaded}))
                os.replace(partial, kept)
                # The workflow saves the directory to the Actions cache only after an API read, keyed by this
                # read's time (a cache key may hold no `:`), never by the run.
                (kept.parent.parent / SNAPSHOT_FETCHED_MARKER).write_text(stamp.strftime("%Y%m%dT%H%M%SZ"))
            except OSError:
                pass  # only a saving: the next step reads the API again
        return loaded

    def download(self, artifact: Mapping[str, Any]) -> bytes:
        """One artifact's zip archive (one API request)."""
        # The download answers with a redirect to signed blob storage, which must
        # not receive the token, so follow it by hand.
        download = urllib.request.Request(str(artifact["archive_download_url"]), headers=self.headers)
        if deadline_http.request is _ORIG_DEADLINE_REQUEST:
            status, _, headers = _HTTP_POOL.request(download, self._timeout(15), follow_redirects=False)
        else:
            status, _, headers = deadline_http.request(download, self._timeout(15), follow_redirects=False)
        github_spend.record(self.headers["Authorization"], headers, status)
        if 200 <= status < 300:
            raise RuntimeError("artifact download did not redirect")
        location = headers.get("Location") if status in (301, 302, 303, 307, 308) else None
        if not location:
            raise RuntimeError(f"artifact download failed ({status})")
        blob = urllib.request.Request(location, headers={"User-Agent": self.headers["User-Agent"]})
        if deadline_http.request is _ORIG_DEADLINE_REQUEST:
            return _HTTP_POOL.request(blob, self._timeout(30), follow_redirects=True, raise_errors=True)[1]
        return deadline_http.request(blob, self._timeout(30), raise_errors=True)[1]

    def runs_since(self, workflow: str, since: str, **filters: str) -> list[Mapping[str, Any]]:
        """One page of `workflow`'s runs created at or after `since` (one request)."""
        query = urllib.parse.urlencode({**filters, "created": f">={since}", "per_page": PAGE_SIZE})
        runs = self.get(f"/actions/workflows/{workflow}/runs?{query}").get("workflow_runs") or []
        return [run for run in runs if isinstance(run, Mapping)]

    def pull_request_routes_since(self, since: str, *, exclude_run_id: int | None,
                                  now: dt.datetime | None = None) -> Routed:
        """Where the pull request runs (and main's dispatches) since `since` went, so they are not all guessed.

        One unfiltered page of CI runs, kept to the routed ones (routed_run()),
        so main's full-suite dispatch is counted at no extra request.

        A fork run or the bot's re-run past LAST_OWNED_ATTEMPT never takes an
        owned pool, so it is off them without a lookup (and a fork's own marker is never trusted). For
        the rest, a marker names the owned pool and peak the run took; a
        finished `changes` job whose marker step was skipped means the pick
        was not an owned pool. Any other run (still picking, a lost marker
        upload, a failed lookup, or past ROUTE_LOOKUPS) is replayed.
        """
        runs = [run for run in self.runs_since(CI_WORKFLOW, since)
                if routed_run(run) and run.get("id") != exclude_run_id and run.get("status") != "completed"]
        owned: dict[str, int] = {}
        owned_now: dict[str, int] = {}
        owned_runs: dict[str, int] = {}
        live_now: dict[str, int] = {}
        live_runs: dict[str, int] = {}
        ephemeral = unknown = live_unknown = looked_up = 0
        clock = now or dt.datetime.now(dt.timezone.utc)

        def young(run: Mapping[str, Any]) -> bool:
            age = run_age_minutes(run, clock)
            return age is not None and age < LIVE_WINDOW_MINUTES

        def safe_route(run: Mapping[str, Any]) -> tuple[str, int] | str | None:
            try:
                return self.run_route(run)
            except Exception:  # noqa: BLE001 - one unreadable run is only replayed
                return None

        to_lookup: list[Mapping[str, Any]] = []
        for run in runs:
            if not may_hold_owned_pool(run):
                ephemeral += 1
                continue
            if looked_up >= ROUTE_LOOKUPS:
                unknown += 1
                live_unknown += young(run)
                continue
            looked_up += 1
            to_lookup.append(run)
        if len(to_lookup) == 1:
            routes = [safe_route(to_lookup[0])]
        elif to_lookup:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(to_lookup))) as pool:
                routes = list(pool.map(safe_route, to_lookup))
        else:
            routes = []
        for run, route in zip(to_lookup, routes):
            if isinstance(route, tuple):
                owned[route[0]] = owned.get(route[0], 0) + route[1]
                owned_runs[route[0]] = owned_runs.get(route[0], 0) + 1
                age = run_age_minutes(run, clock)
                owned_now[route[0]] = owned_now.get(route[0], 0) + young_charge(route[1], age)
                if age is not None and age < LIVE_WINDOW_MINUTES:
                    live_now[route[0]] = live_now.get(route[0], 0) + young_charge(route[1], age)
                    live_runs[route[0]] = live_runs.get(route[0], 0) + 1
            elif route == "ephemeral":
                ephemeral += 1
            else:
                unknown += 1
                live_unknown += young(run)
        return Routed(unknown=unknown, owned=owned, ephemeral=ephemeral, owned_now=owned_now, owned_runs=owned_runs,
                      live_now=live_now, live_runs=live_runs, live_unknown=live_unknown)

    def run_route(self, run: Mapping[str, Any]) -> tuple[str, int] | str | None:
        """(owned pool, peak), "ephemeral", or None while this run's pick is unknown."""
        artifacts = self.get(f"/actions/runs/{run['id']}/artifacts?per_page={PAGE_SIZE}").get("artifacts") or []
        marker = run_marker(artifacts, run)
        if marker is not None:
            return marker
        jobs = self.get(f"/actions/runs/{run['id']}/jobs?filter=latest&per_page={PAGE_SIZE}").get("jobs") or []
        for job in jobs:
            if not isinstance(job, Mapping) or job.get("name") != ROUTING_JOB or job.get("status") != "completed":
                continue
            steps = [step for step in job.get("steps") or []
                     if isinstance(step, Mapping) and step.get("name") == MARKER_STEP]
            if steps and all(step.get("conclusion") == "skipped" for step in steps):
                return "ephemeral"
        return None

    def runners(self, *, use_state: bool = True, include_repository: bool = True) -> list[Mapping[str, Any]]:
        """The repository runners plus explicitly approved organization groups.

        Capacity rechecks after a wait use use_state=False: the workflow's
        document retains the same observation throughout that run.

        Organization-only fallback tokens use include_repository=False: they
        cannot list repository registrations, but can still read the approved
        organization groups visible to this repository. A trusted shared census
        remains usable with either token.

        The glaeda minis and GCP Linux pool are organization runners, which
        the repository endpoint does not list. Listing those groups needs the
        App's organization permission "Self-hosted runners: read" (ci.yml
        mints the token with it). The existing glaeda group remains required;
        the GCP group is optional for installations where that pool is not
        visible. An advertised approved group that cannot be read raises so
        callers fall back to a snapshot instead of treating an incomplete
        listing as idle.
        """
        document = runner_state(self.repo) if use_state else None
        if document is not None:
            print("Runner state: trusted repository document (no runner API requests)", file=sys.stderr)
            return census_runners(document)
        found = ({runner.get("id"): runner for runner in self._runner_pages(f"/repos/{self.repo}/actions/runners")}
                 if include_repository else {})
        self._keep_reserve()
        owner, _, name = self.repo.partition("/")
        try:
            groups = self.get_api(f"/orgs/{owner}/actions/runner-groups?per_page={PAGE_SIZE}"
                                  f"&visible_to_repository={urllib.parse.quote(name)}").get("runner_groups") or []
            self._keep_reserve()
            by_name = {
                group.get("name"): group
                for group in groups
                if isinstance(group, Mapping) and isinstance(group.get("name"), str)
            }
            group = by_name.get(RUNNER_GROUP)
            if not isinstance(group, Mapping) or not isinstance(group.get("id"), int):
                raise RuntimeError(f"no runner group {RUNNER_GROUP} is visible to {self.repo}")
            group_paths: list[str] = []
            for group_name in APPROVED_RUNNER_GROUPS:
                group = by_name.get(group_name)
                if group_name != RUNNER_GROUP and group is None:
                    # Older installations may not expose the GCP pool yet;
                    # it can still be selected only when explicitly listed.
                    continue
                if not isinstance(group, Mapping) or not isinstance(group.get("id"), int):
                    raise RuntimeError(f"no runner group {group_name} is visible to {self.repo}")
                group_paths.append(f"/orgs/{owner}/actions/runner-groups/{group.get('id')}/runners")
            org: list[Mapping[str, Any]] = []
            if len(group_paths) == 1:
                org.extend(self._runner_pages(group_paths[0]))
            elif group_paths:
                with concurrent.futures.ThreadPoolExecutor(max_workers=len(group_paths)) as pool:
                    for batch in pool.map(self._runner_pages, group_paths):
                        org.extend(batch)
        except urllib.error.HTTPError as error:
            if rate_limited(error):
                raise RateLimited(f"approved org runner groups unread: the routing token's GitHub quota is "
                                  f"spent (HTTP {error.code}, X-RateLimit-Reset="
                                  f"{(error.headers or {}).get('X-RateLimit-Reset')})") from error
            raise RuntimeError(f"approved org runner group unreadable (HTTP {error.code}); the routing "
                               "App needs the organization permission Self-hosted runners: read") from error
        found.update((runner.get("id"), runner) for runner in org)
        return list(found.values())

    def _runner_pages(self, path: str) -> list[Mapping[str, Any]]:
        """Every registration of a runner listing: pages until its total_count (see RUNNER_LIST_MAX_PAGES).

        A listing longer than the bound is read to the bound and named in a warning, never silently cut."""
        found: list[Mapping[str, Any]] = []
        limit = runner_list_max_pages()
        total: int | None = None
        for page in range(1, limit + 1):
            if page > 1:
                self._keep_reserve()
            listing = self.get_api(f"{path}?per_page={PAGE_SIZE}&page={page}") or {}
            batch = listing.get("runners") or []
            found.extend(runner for runner in batch if isinstance(runner, Mapping))
            if type(listing.get("total_count")) is int:
                total = listing["total_count"]
            if len(batch) < PAGE_SIZE or (total is not None and len(found) >= total):
                break
        else:
            if total is None or len(found) < total:
                print(f"::warning title=live runner listing::{path.split('?')[0]}: read {len(found)} of "
                      f"{total if total is not None else 'more'} registrations ({limit} pages, "
                      f"{RUNNER_LIST_PAGES_VARIABLE}); the newest are unread", file=sys.stderr)
        return found

    def pull_request_runs_since(self, since: str, *, exclude_run_id: int | None) -> int:
        """CI pull request runs created at or after `since` and still in flight (one request).

        A finished run (cancelled, superseded, or one with no macOS work)
        holds no pool, so it is not replayed. Each replayed run weighs one
        job, its compile admission: pull request runs are compile-only by
        default, so a full-suite run's later jobs are under-counted.
        """
        runs = self.runs_since(CI_WORKFLOW, since, event="pull_request")
        return count_in_flight(runs, exclude_run_id=exclude_run_id)


def summary(choice: Choice, snapshot: Mapping[str, Any] | None, *, now: dt.datetime,
            owned_slots: Mapping[str, int] | None = None, problems: Sequence[str] = (),
            owned_jobs: Sequence[str] = (), admission_runner: str = "", side: str = "",
            light_side: str = "", light_lanes: Sequence[str] = ()) -> str:
    runner = choice.runner or "each job's default (MACOS_RUNNER_PR or its fallback)"
    lines = ["### macOS pool for this run", "", f"- Pool: `{runner}`", f"- Why: {choice.reason}"]
    if choice.xcode_app:
        lines.append(f"- Xcode: `{choice.xcode_app}`")
    if choice.retry_runner:
        lines.append(f"- Jobs on `{choice.runner}`: {', '.join(owned_jobs) or 'none'}; every other job, "
                     f"and a re-run of failed jobs, goes to: `{choice.retry_runner}`")
    if choice.root_runner:
        lines.append(f"- Root jobs among them ({ROOT_JOBS}) take `{choice.root_runner}`")
    if light_lanes:
        lines.append(f"- Side lanes on the light minis: {', '.join(light_lanes)} take `{light_side}`")
    if side:
        lines.append(f"- Side lanes among them ({', '.join(SIDE_LANE_JOBS)}) take `{side}`"
                     + (" unless on the light minis" if light_lanes else ""))
    if admission_runner:
        labels = " + ".join(f"`{label}`" for label in json.loads(admission_runner))
        lines.append(f"- Compile admission takes {labels}: an idle root runner kept a build of this run's merge base")
    for problem in problems:
        lines.append(f"- **Error:** {problem}; that pool gets no machines")
    if isinstance(snapshot, Mapping) and snapshot.get("source") == "live":
        lines.append("- No janitor snapshot: owned pools read live from the runners API:")
        for label in sorted(owned_slots or {}):
            lines.append(f"  - {describe(snapshot, label, owned_slots)}")
    elif isinstance(snapshot, Mapping) and isinstance(snapshot.get("pools"), Mapping):
        age = snapshot_age_minutes(snapshot, now)
        lines.append(f"- Queue seen by the janitor at {snapshot.get('generated_at')}"
                     + (f" ({round(age)} min before this run)" if age is not None else "") + ":")
        for label in [*POOLS, *sorted(owned_slots or {})]:
            lines.append(f"  - {describe(snapshot, label, owned_slots)}")
    return "\n".join(lines) + "\n"


def main(argv: Sequence[str] | None = None, env: Mapping[str, str] | None = None) -> int:
    env = os.environ if env is None else env
    routed, drift = routable_xcode_app(env.get(PR_XCODE_VARIABLE), env.get("OWNED_SLOTS"))
    if drift:
        # Keep the requested pin in the job environment. The repository-variable check fails the rollout,
        # and a live run with stale slots falls through without silently changing its toolchain.
        print(f"::warning title={PR_XCODE_VARIABLE}::{drift}")
        env = {**env, PR_XCODE_VARIABLE: routed}
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--snapshot", help="read the snapshot from this file instead of the API")
    args = parser.parse_args(argv)
    now = dt.datetime.now(dt.timezone.utc)
    repo = env.get("GITHUB_REPOSITORY") or ""
    token = env.get("GH_TOKEN") or env.get("GITHUB_TOKEN") or ""
    run_id = (env.get("GITHUB_RUN_ID") or "").strip()
    attempt = (env.get("GITHUB_RUN_ATTEMPT") or "").strip()

    def client() -> GitHub:
        if not token or not repo:
            raise RuntimeError("GH_TOKEN and GITHUB_REPOSITORY are required")
        return GitHub(token, repo)

    def fetch() -> Mapping[str, Any] | None:
        if args.snapshot:
            with open(args.snapshot, encoding="utf-8") as handle:
                return json.load(handle)
        return client().snapshot(now=now, branch=(env.get("POOL_SNAPSHOT_BRANCH") or SNAPSHOT_BRANCH))

    def count_routed(since: str) -> int:
        if args.snapshot:
            return 0
        return client().pull_request_routes_since(
            since, exclude_run_id=int(run_id) if run_id.isdigit() else None, now=now)

    event = env.get("EVENT_NAME") or ""
    ref = env.get("GITHUB_REF") or ""
    on_main = event == "workflow_dispatch" and ref == MAIN_REF
    # The changes job's routing, when the step runs after it; without it every
    # run is charged the most machines any run can hold.
    plan = FULL_RUN if "RUN_MACOS" not in env else run_plan(
        macos=env.get("RUN_MACOS"), full_suite=env.get("RUN_FULL_SUITE"),
        remote_daemon=env.get("RUN_REMOTE_DAEMON"),
        swift_packages=env.get("RUN_SWIFT_PACKAGES"), release_build=env.get("RUN_RELEASE_BUILD"))
    # What an owned pool must have free for the whole run: its owned-eligible
    # jobs at their peak.
    jobs = owned_peak(plan)
    # The org App's token (ci.yml mints it for same-repository pull requests
    # only) reads which owned runners are idle now. Without it, or on any
    # error, the slot counts and the snapshot decide as before.
    live_owned = online = None
    live_runners: list[Mapping[str, Any]] | None = None
    route_token = (env.get("ROUTE_TOKEN") or "").strip()
    if route_token and repo and not args.snapshot and (env.get("POOL_OWNED") or "").strip() == "1":
        try:
            labels = owned_pools(env.get(PR_XCODE_VARIABLE), env.get("POOL_ORDER"))
            # Each pool's root runners too; choose() keeps those with a root count.
            labels += tuple(root_label(label) for label in labels)
            live_runners = GitHub(route_token, repo).runners() if labels else None
            live_owned = live_owned_free(live_runners, labels) if live_runners is not None else None
            online = live_online(live_runners, labels) if live_runners is not None else None
        except Exception as error:  # noqa: BLE001 - the snapshot path still decides
            print(f"::warning title=live owned capacity::could not list runners ({error}); using the snapshot")
            live_owned = online = live_runners = None
    # Which owned labels route, and their machines: the online runners when they were read, the
    # variable only when they could not be (routing_slots()).
    routing = routing_slots(env.get("OWNED_SLOTS"), env.get(PR_XCODE_VARIABLE), live_runners,
                            env.get("POOL_ORDER"))
    routing_raw = env.get("OWNED_SLOTS") if live_runners is None else json.dumps(routing)
    # GUI capacity is pool-specific. An office GUI runner must not reduce the
    # root demand of a headless AWS candidate; place() independently checks
    # the selected pool's own GUI label after the pick.
    root_jobs_by_pool = {
        label: root_peak(plan, routing.get(gui_label(label), 0) > 0)
        for label in owned_pools(env.get(PR_XCODE_VARIABLE), env.get("POOL_ORDER"))
    }
    # As many side lanes as the light minis' side runners idle now (light_side_lanes()) take them: the pool
    # picked below then holds admission, what follows it and the other side lanes.
    light_side, side_lanes = "", ()
    if live_runners is not None and attempt in ("", "1") and event == "pull_request" and env.get("HEAD_REPO") == repo:
        light_side, side_lanes = light_side_lanes(plan, live_runners, routing, env.get(PR_XCODE_VARIABLE),
                                                  env.get("POOL_ORDER"))
    if side_lanes:
        plan = dataclasses.replace(plan, side=tuple(key for key in plan.side if key not in side_lanes))
        jobs = owned_peak(plan)
        light = pool_label(light_side)
        if live_owned is not None and light in live_owned:
            # The side runners just claimed carry the light pool label too: no longer free for this pick.
            live_owned = {**live_owned, light: max(0, live_owned[light] - len(side_lanes))}
    choice, snapshot = choose(
        event=event,
        ref=ref,
        repo=repo,
        head_repo=env.get("HEAD_REPO") or "",
        default_runner=env.get("DEFAULT_RUNNER") or "",
        overflow=env.get("POOL_OVERFLOW"),
        order=env.get("POOL_ORDER"),
        max_queued=env.get("POOL_MAX_QUEUED"),
        owned=env.get("POOL_OWNED"),
        owned_slots=routing_raw,
        jobs=jobs,
        split=env.get("POOL_OWNED_SPLIT"),
        root_jobs=root_jobs_by_pool,
        triggering_actor=env.get("GITHUB_TRIGGERING_ACTOR"),
        xcode_pins={variable: env.get(variable) or ""
                    for variable in {*POOLS.values(), PR_XCODE_VARIABLE} if variable},
        fetch=fetch,
        count_routed=count_routed,
        now=now,
        run_attempt=int(attempt) if attempt.isdigit() else 1,
        live_owned=live_owned,
        live_online=online,
        queue_rounds=env.get("POOL_QUEUE_ROUNDS") or "",
    )
    pr_xcode_app = env.get(PR_XCODE_VARIABLE)
    # Only a same-repository pull request (and main's dispatch) reads the slots;
    # ci.yml blanks the pin everywhere else, so checking there would flag a
    # class entry on every run.
    same_repo_pr = event == "pull_request" and env.get("HEAD_REPO") == repo or on_main
    problems = (slot_problems(env.get("OWNED_SLOTS"), pr_xcode_app)
                if same_repo_pr and (env.get("POOL_OWNED") or "").strip() == "1" else [])
    for problem in problems:
        # An error, not a warning: a malformed entry silently takes the
        # fleet out of the order (a bare `40` did for 30 minutes on 2026-09-25).
        print(f"::error title={SLOTS_VARIABLE}::{problem}")
    # A persistent pick names the jobs that take it; every other job of the
    # run takes retry_runner. The marker's jobs are the owned machines held.
    owned_slots = routing
    gui_label_out = gui_runner(choice, owned_slots)
    if owned_class(choice.runner) == LIGHT_CLASS:
        # The light pool's own pick places no universal Release compile; it keeps MACOS_RUNNER_26.
        plan = dataclasses.replace(plan, side=tuple(key for key in plan.side if key != RELEASE_BUILD_JOB))
    owned_jobs, held = (place(plan, choice.owned_budget, choice.root_budget if choice.root_runner else None,
                              bool(gui_label_out))
                        if persistent(choice.runner) else ((), plan.peak))
    # Admission on a root runner whose kept build is of this run's merge base
    # (see "Warm affinity" above). Attempt 1 only: only it is placed, and
    # ci-macos.yml reads both outputs on attempt 1 only.
    admission_runner = ""
    admission_route = ""
    admission_warm: list[list[str]] = []
    # CI_OWNED_WARM off ignores the snapshot's `warm`, so the switch alone
    # turns affinity off.
    if (attempt in ("", "1") and env.get("OWNED_WARM") == "1" and choice.root_runner and ADMISSION_JOB in owned_jobs
            and snapshot):
        # The warm runners' names by tier (merge base, then this pull request),
        # for ci-macos.yml's admission-placement, which re-reads the runners
        # just before admission queues.
        admission_warm = warm_tiers(env.get("MERGED_ONTO"), snapshot.get("warm"), env.get("PR_NUMBER"))
        if live_runners is not None:
            # Cost routing (warm_distance.py): expected wait plus predicted compile per root runner, a
            # busy warm one included when the rescue budget covers its wait, against the root label.
            from pathlib import Path  # noqa: PLC0415
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            import warm_distance  # noqa: PLC0415
            try:
                if distance_routing(env):
                    # Every mini's kept builds by the hook's near/far/rebuild distance, with the
                    # builds kept since the snapshot folded in live (owned_warm_state.live_warm()).
                    import owned_warm_state  # noqa: PLC0415
                    warm = snapshot.get("warm") if isinstance(snapshot.get("warm"), Mapping) else {}
                    if token and repo and not args.snapshot:
                        warm = owned_warm_state.live_warm(
                            client(), warm, now, generated_at=parse_time(str(snapshot.get("generated_at") or "")))
                    admission_runner, route = warm_distance.picker_distance_route(
                        live_runners, choice.root_runner, merged_onto=env.get("MERGED_ONTO"),
                        pr_number=env.get("PR_NUMBER"), snapshot={**snapshot, "warm": warm}, workspace=Path.cwd(),
                        queue_rounds=parse_queue_rounds(env.get("POOL_QUEUE_ROUNDS")), now=now,
                        warm_key=warm_key, runner_label=runner_label, member=runner_member)
                    route["live"] = warm.get("live")
                else:
                    admission_runner, route = warm_distance.picker_route(
                        live_runners, choice.root_runner, merged_onto=env.get("MERGED_ONTO"),
                        pr_number=env.get("PR_NUMBER"), snapshot=snapshot, workspace=Path.cwd(),
                        queue_rounds=parse_queue_rounds(env.get("POOL_QUEUE_ROUNDS")), now=now,
                        warm_key=warm_key, runner_label=runner_label)
                print(f"warm routing: {route.get('why')} {json.dumps(route, sort_keys=True)}")
                admission_route = json.dumps(warm_distance.route_record(route), separators=(",", ":"),
                                             sort_keys=True)
            except Exception as error:  # noqa: BLE001 - a routing hint never costs the pool pick
                admission_runner = admission_route = ""
                print(f"::warning title=warm routing::{type(error).__name__}: {error}"[:300])
    side = side_runner(choice, owned_slots)
    if not (side_lanes and persistent(choice.runner)):
        light_side, side_lanes = "", ()
    else:
        owned_jobs = owned_jobs + side_lanes
        if choice.runner == pool_label(light_side):
            # The light pool's own pick: its side lanes are its machines too, and the janitor
            # (marker_peaks()) takes them off the marker's peak for the root share.
            held += len(side_lanes)
    text = summary(choice, snapshot, now=now, owned_slots=owned_slots, problems=problems,
                   owned_jobs=owned_jobs, admission_runner=admission_runner, side=side,
                   light_side=light_side, light_lanes=side_lanes)
    print(text)
    if env.get("GITHUB_STEP_SUMMARY"):
        with open(env["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as handle:
            handle.write(text)
    if env.get("GITHUB_OUTPUT"):
        with open(env["GITHUB_OUTPUT"], "a", encoding="utf-8") as handle:
            handle.write(f"runner={choice.runner}\nxcode_app={choice.xcode_app}\n"
                         f"persistent={'true' if persistent(choice.runner) else 'false'}\n"
                         f"retry_runner={choice.retry_runner}\njobs={held}\n"
                         # The owned jobs placed, which may exceed the machines
                         # held: the jobs after admission reuse its machine.
                         f"placed={len(owned_jobs)}\n"
                         # What the root jobs in owned_jobs take instead of
                         # the pool label, on attempt 1.
                         f"root_runner={choice.root_runner}\n"
                         # What the side lanes in owned_jobs take instead of
                         # the pool label, on attempt 1.
                         f"side_runner={side}\n"
                         # The side lanes in owned_jobs that take light_side_runner
                         # instead of side_runner (light_side_lanes()), delimited
                         # like owned_jobs, or "".
                         f"light_side_runner={light_side}\n"
                         f"light_side_jobs={' ' + ' '.join(side_lanes) + ' ' if side_lanes else ''}\n"
                         # What the gui-token jobs (cli-product-tests)
                         # take instead of the root label: one runner per mini
                         # carries it (gui_runner()), or "".
                         f"gui_runner={gui_label_out}\n"
                         # JSON labels for admission's attempt 1: the root label
                         # and the static label of the runner warm for this
                         # run's merge base, or "".
                         f"admission_runner={admission_runner}\n"
                         # The picker's costs behind it (warm_distance.route_record()), JSON or "":
                         # admission records them for ci-dash's Estimates view.
                         f"admission_route={admission_route}\n"
                         # JSON tiers of the names of the root runners warm for
                         # this run's merge base, then its pull request, or ""
                         # (admission_placement.py).
                         f"admission_warm={json.dumps(admission_warm, separators=(',', ':')) if admission_warm else ''}\n"
                         # Space-delimited with a space at each end, so each job's
                         # contains(' <key> ') test matches whole keys only.
                         f"owned_jobs={' ' + ' '.join(owned_jobs) + ' ' if owned_jobs else ''}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
