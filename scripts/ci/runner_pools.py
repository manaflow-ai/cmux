#!/usr/bin/env python3
"""Keep the RUNNER_POOLS repository variable pointed at a live member of each runner pool.

Leo, 2026-10-28: "Bro, I thought we already had logic to automatically route shit. How can we
still have pins like this? I hate pins. Like, just pin the set of the shit that isn't hilariously
slow." and "Where the fuck are the generalized solution to all these fucking problems that these
incessant fucking pins?"

One routing source. `.github/runners.json` declares each pool once (`pools`: a class of work and
its ordered members). The repository variable RUNNER_POOLS holds, for each pool, the member jobs
run on now, as one JSON object. A job writes

    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || fromJSON(vars.RUNNER_POOLS).linux }}

and never a label of its own (tests/test_ci_runner_set.py). A picker's output still comes first
where a run needs its own choice (owned Macs, warm affinity); the pool is what follows it.

This script is the one writer, and it only chooses: each pass (ci-cloud-overflow-probe.yml's
watch job, every 10 minutes, with the token the overflow switch already uses) it

- reads per-label start evidence (label_evidence()):
  - the overflow probe's per-label health, CI_CLOUD_LABEL_HEALTH (`labels`: label -> "started"
    or "stalled"; the switch probes every x64 Linux size a pool can point at, cloud_overflow_switch.HEALTH_LABELS),
    read live through the API so it is this run's and not the job's start value;
    used while its `checked` is at most HEALTH_MAX_AGE old. A "stalled" counts only beside a fresh, complete
    janitor snapshot (below), which tells a dead size from one the vCPU cap keeps full; without one a stall
    adds no mark (2026-11-18 11:37Z: a 403 snapshot read and four sizes falsely marked dead);
  - the queue janitor's snapshot (macos-pool-load), only while its `generated_at` is at most
    SNAPSHOT_MAX_AGE old: a Blacksmith label in `pools` whose oldest
    queued job has waited BLACKSMITH_STALL_MINUTES (simple_pool_picker.blacksmith_stalled()) while
    nothing runs there and `label_started` shows no start since that job began to wait
    (started_nothing_while_queued(): the queue is not first in, first out, so the wait alone
    proves nothing), and the dead-label entries
    (`dead_labels`, cmux#27114: `label` joined with "," and `live`, members that started jobs).
    The snapshot's `starved` and `unserved` describe owned (glaeda-*) labels, which are never
    pool members, so they are not read;
  - a label whose `label_started` is within RECENT_START is serving and never dead, whatever the
    probe saw (recently_started()): under Blacksmith's org vCPU cap a probe can wait out its
    minutes on a size that keeps starting jobs. This holds for a truncated snapshot too (the queue
    outgrew one sweep): its queue counts are partial and decide nothing, but its starts are starts;
- marks dead labels in RUNNER_POOLS' `_dead` (label -> when last seen dead). A mark expires after
  DEAD_TTL unless seen again; evidence that the label started a job clears it at once. A mark expires
  only on a pass whose evidence covers its label (evidence_covers()): the probe's health for the sizes
  it probes, the janitor's snapshot for the rest. Unknown stays unknown: in watch run 41279880300
  (2026-11-01 06:12-06:23Z) every read returned 403, the marks expired with no evidence at all, and
  the linux pool went from 16 back to the stalled 32 vCPU size;
- remembers in `_served` (label -> when first seen) each owned Mac fleet Linux VM label (OWNED_EPHEMERAL_LINUX) the
  evidence above saw start a job, and passes over such a label until it has: its runners are one-job scale-set
  clones that register only when a job is handed to them, so with no reader queued there nothing ever marked it dead
  and the pool led with a label no runner had ever taken (2026-11-22 ~07:26Z, linux_owned_small on
  glaeda-linux-arm64; unproven());
- points each pool at its first member with no mark. With every member marked it keeps its first member: a pool
  never names a label outside its declared members (allowed()). A release valve to the next smaller size
  (cmux#45852) sent linux_16 and linux_8 to 2 vCPU on 2026-11-18 from 13:18Z, where cmux-tui's thin legs took
  25-44 min instead of 2-8 and 7 aarch64 legs failed with rustc OOM (job 134837837144). A Blacksmith
  Linux pool lists its smaller sizes before its larger ones (grows_before_shrinking(), checked by
  spec_problems()), so a size stalled by the org's vCPU cap moves its jobs down, never up into the sizes the
  cap starves first;
- writes RUNNER_POOLS only when something changed. A value that does not match the schema
  (parse_value()) is replaced from the declared defaults, never crashed on.

LINUX_RUNNER predates RUNNER_POOLS and most Linux runs-on still read it (`vars.LINUX_RUNNER || ...`),
so each pass also writes the linux pool's live member to it (MIRRORS, mirror_writes()) unless the
overflow switch's record names it among the variables it changed, and --check fails while it names a
label outside the pool.

Other variables hold one raw Blacksmith Linux label that runs-on reads ahead of a pool (RAW_LABEL_VARS:
LINUX_BUILD_RUNNER, LINUX_RUNNER_DARWIN_CROSS, CI_TRUSTED_RUNNER, ...). Each pass moves one that names a `_dead`
label to the nearest live size of the same image, records the label it left in RUNNER_POOLS' `_raw_home`, and
moves it back once that label leaves `_dead` (raw_homes(), raw_writes()); each move is a workflow warning. A value
that is not a Blacksmith Linux pool label is left alone.

Moving jobs already queued on a dead member is not done here: GitHub binds a job's label when it
creates the job. The queue janitor reports dead labels (cmux#27114) but re-runs nothing for a pool
that starts no job at all, so on 2026-11-18 runs queued on dead 4, 8 and 16 vCPU waited hours.
The watch's next step, `cloud_overflow_switch.py --rescue-dead`, force-cancels and re-runs those
runs once (dead_labels() there), and they then read the pool's new member.

Every member is a Blacksmith label or, as a pool's first member only, an owned Linux label: one of the owned Mac
fleet's Linux VM labels (OWNED_EPHEMERAL_LINUX: one job per fresh VM clone, so it is ephemeral too), or, for an x64
pool not marked `"ephemeral_only": true`, the owned GCP pool's label (OWNED_GCP_LINUX), which Blacksmith's runners
never take, so those pools run on our machines and Blacksmith is only their overflow. A job reading a pool can never
land on an owned Mac, whoever started it; a job that needs a fresh machine (secrets, write tokens, a fork's pull
request) reads an ephemeral_only pool (linux_4) or sends a fork's pull request to a Blacksmith label before it.
An owned Linux member is a small fleet: once its oldest queued job has waited BLACKSMITH_STALL_MINUTES, running or
not, it is marked dead (label_evidence()) and the pool takes its Blacksmith members until that queue drains. Owned Macs come first through a picker's output (the routing order: owned Macs, then
Blacksmith macOS), never through a pool, and signing jobs move through the signing picker. A pool
that must run GitHub-hosted (npm and PyPI provenance accept only GitHub's OIDC) says
`"hosted": true` with its reason; no other pool may name a GitHub-hosted label.

--check validates a RUNNER_POOLS value (every pool set, each to one of its own members) and the
MIRRORS variables (each a member of its pool unless the overflow record changed it).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sys
from collections.abc import Iterable, Mapping, Sequence
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pr_runner_pool  # noqa: E402  (its GitHub client reads the janitor snapshot)
import runner_label_policy  # noqa: E402  (the nightly slot's label bound)
import simple_pool_picker  # noqa: E402  (the one Blacksmith stall rule)

ROOT = Path(__file__).resolve().parents[2]
RUNNERS = ROOT / ".github" / "runners.json"
VARIABLE = "RUNNER_POOLS"
# Written by the overflow switch every probe run (cloud_overflow_switch.HEALTH_VARIABLE, label_health()).
HEALTH_VARIABLE = "CI_CLOUD_LABEL_HEALTH"
# Variables older than RUNNER_POOLS that runs-on still read (`vars.LINUX_RUNNER || '<label>'`, about 250
# jobs over main and feat-cmux-next), each with the pool it follows. Nothing kept them live: on
# 2026-10-31 LINUX_RUNNER still held blacksmith-4vcpu-ubuntu-2404, a size outside the runner set that
# had stopped starting jobs, while RUNNER_POOLS.linux was blacksmith-32vcpu-ubuntu-2404; about 520
# jobs sat queued on it, the oldest for over an hour. Each pass now writes the pool's live member to
# them too (mirror_writes()), and --check fails while one names a label outside its pool.
MIRRORS = {"LINUX_RUNNER": "linux", "CMUX_CHANNEL_X86_64_RUNNER": "linux_16"}
# The fat x86_64 channel is a managed override. Keep it on the same live pool member as
# linux_16 so a stale provider-specific label cannot hold every channel build in queue.
MANAGED_MIRRORS = frozenset({"CMUX_CHANNEL_X86_64_RUNNER"})
# The persistent Linux pool's labels (cmux-runner-pool VMs; signing_runner_variables.SIGNING_ISOLATION_DEFERRED).
PERSISTENT_LINUX_POOL_LABELS = frozenset({"cmux-fleet-linux-x64", "cmux-linux"})
# The key owned_readings() adds to `online` when the janitor's roster read succeeded: only then does a sized owned label
# missing from it mean "no runner carries it" rather than "not read".
SIZED_ROSTER_READ = "\0roster-read"
# Variables that hold one raw Blacksmith Linux label and that runs-on reads ahead of a Linux pool or literal
# (`vars.X || ... fromJSON(vars.RUNNER_POOLS).linux_16`, `vars.X || 'blacksmith-...-ubuntu-2404'`), on main or
# feat-cmux-next. They follow no pool, so moving a pool off a dead label left them on it: on 2026-11-18
# LINUX_BUILD_RUNNER and LINUX_RUNNER_DARWIN_CROSS still named blacksmith-32vcpu-ubuntu-2404 (dead since 23:11Z the
# day before) until they were moved by hand at 04:40Z, with about 1,706 jobs queued there that never started. Each
# pass moves such a variable off a label `_dead` names to the nearest live size of its image (raw_substitute()),
# keeps where it came from in RUNNER_POOLS' `_raw_home`, and moves it back once that label leaves `_dead`
# (raw_homes(), raw_writes()). A value that is no Blacksmith Linux pool label (an owned runner, a hosted label,
# unset) is never touched. tests/test_ci_runner_pools.py fails when a main workflow reads another variable that way.
# macOS variables are never here: macOS moves through its pickers and the overflow switch.
RAW_LABEL_VARS = (
    "CI_CLASSIC_NIGHTLY_MINI",
    "CI_COMPILE_CHECK_GATEWAY",
    "CI_CONTROL_RUNNER",
    "CI_LINUX_GATE_OWNED_RUNNER",
    "CI_NIGHTLY_NEXT_BUILD_RUNNER",
    "CI_TEST_COMPILE_GATEWAY",
    "CI_TRUSTED_RUNNER",
    # feat-cmux-next's cmux-tui fat-LTO legs read `vars.CMUX_TUI_FAT_RUNNER || ... RUNNER_POOLS).linux_32` (cmux-tui-artifacts.yml,
    # cmux-tui-build-package.yml). The coverage test reads main's workflows only, so it never saw them, and the variable
    # stayed on blacksmith-32vcpu-ubuntu-2404 (set by hand 2026-12-06) with no writer to move it off a dead size.
    "CMUX_TUI_FAT_RUNNER",
    "LINUX_ARM64_RUNNER",
    "LINUX_BUILD_RUNNER",
    "LINUX_RUNNER_DARWIN_CROSS",
)
RAW_HOME_KEY = "_raw_home"
# The smallest size a RAW_LABEL_VARS variable may move to (memory_floor()): the cmux-tui tree build's fat-LTO legs
# (cmux-tui-build-package.yml plan-build) were SIGKILLed out of memory on 4 and 2 vCPU on 2026-11-18.
# CMUX_TUI_FAT_RUNNER's fat musl leg refuses a runner under FAT_LEG_MIN_GIB (24 GiB), so 8 vCPU (32 GB) is its floor too.
RAW_LABEL_MIN_VCPU = {"CMUX_TUI_FAT_RUNNER": 8, "LINUX_BUILD_RUNNER": 8, "LINUX_RUNNER_DARWIN_CROSS": 8}
# Size tiers use the same vCPU ladder as the Blacksmith labels. A tier identifies machine capacity.
# EPHEMERAL separately identifies labels whose runners are destroyed after a job.
TIER_LINUX = re.compile(r"^cmux-linux-(\d+)vcpu$")


class TierAware:
    """A label pattern that also matches the size-tier label of the Blacksmith label it describes."""

    def __init__(self, pattern: str) -> None:
        self.pattern = re.compile(pattern)

    def match(self, label: object) -> "re.Match[str] | None":
        if not isinstance(label, str):
            return None
        return self.pattern.match(TIER_LINUX.sub(r"blacksmith-\1vcpu-ubuntu-2404", label))

    def search(self, label: object) -> "re.Match[str] | None":
        return self.match(label)

    def fullmatch(self, label: object) -> "re.Match[str] | None":
        return self.match(label)


BLACKSMITH_LINUX = re.compile(r"^blacksmith-(\d+)vcpu-(ubuntu-[a-z0-9.-]+)$")
# While the overflow switch's record is set, the switch owns those variables (cloud_overflow_switch.py).
OVERFLOW_RECORD = "CI_CLOUD_OVERFLOW_SAVED"
DEAD_KEY = "_dead"
# The queue janitor snapshot's map of label -> when a runner last took a job asking for it
# (queue_janitor.LABEL_STARTED_KEY).
LABEL_STARTED_KEY = "label_started"
UPDATED_KEY = "_updated"
# Owned Mac fleet Linux VM labels seen starting a job at least once: label -> when first seen (unproven()).
SERVED_KEY = "_served"
# A label the janitor's `label_started` shows starting a job this recently is serving, whatever a probe saw: it is
# never marked dead, and a mark on it clears (label_evidence()). Blacksmith caps the org on vCPUs at once, so under
# load a probe can wait out its PROBE_MINUTES on a size that keeps starting jobs: at 02:00:26Z on 2026-11-18
# RUNNER_POOLS marked blacksmith-4vcpu-ubuntu-2404 dead while it had completed 11 jobs and ran 6 since 01:05Z.
RECENT_START = dt.timedelta(minutes=15)
# A controller need-class label (cmux-need-<words>) a job asks for literally, as CMUX_CHANNEL_X86_64_RUNNER's value
# does: its runners register per job from one controller, so while that controller's host is down the label starts
# nothing and every job on it waits for good (2026-12-11..14, the x86_64 channel's fat runner). The janitor writes
# each such label's queue under NEED_KEY (queue_janitor.need_queues()); one that started no job in NEED_STALL while a
# job waited, and runs none, is marked dead (label_evidence()), so a reader that checks `_dead`
# (cmux-machine-channel.yml's linux_fat_runner) takes its fallback. A pattern, never a name: every need label alike.
NEED_LABEL = re.compile(r"^cmux-need-[a-z0-9]+(?:-[a-z0-9]+)*$")
NEED_KEY = "need"
NEED_STALL = RECENT_START
LINUX_SIZE = re.compile(r"^blacksmith-(\d+)vcpu-(ubuntu-\d+(?:-arm)?)$")
# A dead mark lasts this long unless seen again. The probe runs every 10 minutes and the janitor
# sweeps about as often, so a label that is still dead is marked again before its mark expires,
# and one that recovered is used again within half an hour (or at once when it starts a job).
DEAD_TTL = dt.timedelta(minutes=30)
# Proof by kind (proof_problem()): a label is judged by what can show it alive. A persistent label (its runners stand
# registered: the owned GCP pool, PERSISTENT_LINUX_POOL_LABELS) needs a runner online; a per-job label (one runner
# registers per queued job and leaves after it: Freestyle, the owned Mac fleet Linux VMs) lists no idle runner, so
# only a start shows it alive; a Blacksmith label has the vendor's signal (the probe, label_evidence()). A pool moves
# onto a per-job label only after a start there within PER_JOB_PROOF, and after a full mark on it expires only after a
# start later than the mark, waiting at most PROOF_WAIT_CAP before it tries the label again. At 13:27Z on 2026-11-26
# the full mark on cmux-freestyle-linux-x64 from 12:51Z expired on schedule and linux, linux_2 and linux_8 moved
# back onto it with nothing showing it had room: the coordinator's FIRE read RUNNER_POOLS.linux "set to
# cmux-freestyle-linux-x64". Coordinator's decision, 2026-11-26: "Proof depends on the label's kind: online runners
# for persistent labels, a start seen recently for per-job labels like Freestyle and the owned VMs, and the vendor's
# signal for Blacksmith."
PER_JOB_PROOF = dt.timedelta(minutes=30)
PROOF_WAIT_CAP = dt.timedelta(hours=2)
# Per-job owned label -> the newest start seen there (the janitor's `label_started`, kept across passes).
LAST_START_KEY = "_last_start"
# Per-job owned label -> the time a start must come after before a pool moves onto it (its expired mark, or when a
# move onto it was first refused); dropped once a start comes or PROOF_WAIT_CAP passes.
PROOF_WAIT_KEY = "_proof_wait"
# A Blacksmith macOS label that starts jobs, but too slowly: label -> when its queue was first seen past
# SLOW_SPILL_MINUTES (slow_waits(), reconcile()). label_evidence() never calls such a label dead, since it keeps
# starting jobs, so before this a pool stayed on it however long its jobs waited: from 2026-11-27 18:17Z to 11-28
# 16:15Z (29 janitor snapshots) blacksmith-6vcpu-macos-15 ran 0-6 jobs with its oldest queued job at 40-154 min in
# 13 of them, while blacksmith-6vcpu-macos-26 ran 9-18 with its oldest under 10 min in 21.
SLOW_KEY = "_slow"
# The wait that marks a macOS label slow. A spill moves a pool to its next member only while that member's oldest
# wait is under half of this, and keeps it there while that wait stays under all of it: Blacksmith's macOS vCPUs are
# one pool shared by every size, so a spill onto a busy 6 vCPU macOS 26 starves blacksmith-12vcpu-macos-26 too.
# The mark clears (the pool moves back) once the label's oldest wait is under half of this again. Replayed over the
# same 29 snapshots (tests/fixtures/macos-pool-load-replay.json, `scripts/ci/macos_pool_replay.py replay`), 10,
# 15, 20 and 30 all bring the macos_15 pool's median wait from 21 to 3 min (the swift-check target is a 10 min
# median); 30 cuts the mean further (8 against 15 min) only by staying on macOS
# 26 while its own oldest wait is 27-29 min, where 12 vCPU starves. 20 moves only onto a macOS 26 under 10 min.
SLOW_SPILL_MINUTES = 20.0
# Linux queue target is <= 2 min, and both Blacksmith and Namespace are sponsored (Leo, 2026-12-18: "blacksmith is
# also sponsored and free. we just need to use both."). Waiting 20 min before spilling Linux left ~152/180 Namespace
# vCPU idle while Blacksmith ran 352 vCPU; spill Linux bidirectionally between the two sponsors past 3 min.
SLOW_SPILL_LINUX_MINUTES = 3.0
# Blacksmith x64 Linux sizes spill onto Namespace, and Namespace-led Linux sizes spill symmetrically onto Blacksmith
# (spill_target()): each sponsor's Linux sizes share one account vCPU cap, so a saturated size sheds to the other sponsor.
SLOW_SPILL = re.compile(r"^(?:blacksmith-\d+vcpu-(?:macos-[a-z0-9.-]+|ubuntu-\d{4})|nscloud-ubuntu-\d+\.\d+-amd64-\d+x\d+)$")
SLOW_SPILL_LINUX = re.compile(r"^(?:blacksmith-\d+vcpu-ubuntu-\d{4}|nscloud-ubuntu-\d+\.\d+-amd64-\d+x\d+)$")


def slow_spill_minutes(label: str) -> float:
    """Slow-spill oldest-queue cutoff in minutes: tighter for Linux (two sponsors), SLOW_SPILL_MINUTES for macOS."""
    return SLOW_SPILL_LINUX_MINUTES if SLOW_SPILL_LINUX.match(label) else SLOW_SPILL_MINUTES
# Probe health older than this is from a run that did not finish; it decides nothing.
HEALTH_MAX_AGE = dt.timedelta(minutes=25)
# A janitor snapshot older than this (or undated, or from the future) decides nothing: the age the
# pool picker reads it at (pr_runner_pool.MAX_SNAPSHOT_MINUTES).
SNAPSHOT_MAX_AGE = dt.timedelta(minutes=pr_runner_pool.MAX_SNAPSHOT_MINUTES)
UTC = dt.timezone.utc
# Namespace's x64 Ubuntu labels (nscloud-ubuntu-24.04-amd64-<vCPU>x<GB>): a fresh VM per job, so ephemeral like
# Blacksmith, probed like Blacksmith (cloud_overflow_switch.HEALTH_LABELS) and stalled-out like Blacksmith
# (label_evidence()). A pool lists them after its Blacksmith members, so a pool whose Blacksmith sizes start nothing
# moves to the other sponsor. Leo, 2026-12-06: "we should use more of these linux things we're sponsored now AND by
# blacksmith so we need to use more of them if possible"; "linux is better used on those sponsors i think".
NAMESPACE_LINUX = re.compile(r"^nscloud-ubuntu-\d+\.\d+-amd64-(\d+)x(\d+)$")
# Namespace's macOS labels (nscloud-macos-<release>-arm64-<vCPU>x<GB>): a fresh VM per job, so ephemeral too; the
# probe asks for each one a pool names (cloud_overflow_switch.HEALTH_LABELS).
NAMESPACE_MACOS = re.compile(r"^nscloud-macos-[a-z0-9]+-arm64-\d+x\d+$")
EPHEMERAL = re.compile(r"^(?:blacksmith-\d+vcpu-[a-z0-9.-]+|nscloud-ubuntu-\d+\.\d+-amd64-\d+x\d+"
                       r"|nscloud-macos-[a-z0-9]+-arm64-\d+x\d+)$")


def namespace(label: object) -> bool:
    """A Namespace x64 Ubuntu label (NAMESPACE_LINUX)."""
    return isinstance(label, str) and bool(NAMESPACE_LINUX.match(label))


HOSTED = re.compile(r"^(?:ubuntu|macos|windows)(?:-[\w.-]+)?$")
# The owned Mac fleet's Linux VM labels a pool may lead with (pr_runner_pool.OWNED_EPHEMERAL_LINUX): each runner
# there is a just-in-time runner on a fresh VM clone that takes one job and is discarded, so the ephemeral property
# every pool member needs holds. Named one by one, never a pattern, and only as a pool's first member with a
# Blacksmith member after it (spec_problems()): the fleet is small (one clone per mini at first), so its pool
# overflows to Blacksmith once its queue waits (label_evidence()). Leo, 2026-11-19: "dont we have linux vms set up
# on everybody yet? we shuold" ... "on the fleet".
OWNED_EPHEMERAL_LINUX = frozenset(pr_runner_pool.OWNED_EPHEMERAL_LINUX)


def owned_ephemeral(label: object) -> bool:
    """One of the owned Mac fleet's Linux VM labels (OWNED_EPHEMERAL_LINUX)."""
    return isinstance(label, str) and label in OWNED_EPHEMERAL_LINUX


# The owned GCP Linux pool's label (pr_runner_pool.OWNED_GCP_LINUX). Blacksmith's runners never take it, so an x64
# pool led by it runs on our machines until its queue waits the stall cutoff, then overflows to its Blacksmith
# members (label_evidence(), as for OWNED_EPHEMERAL_LINUX). The persistent pool's runners carry it too, so a pool whose
# jobs need a fresh machine (`"ephemeral_only": true`: secret-bearing and write-token jobs, a fork's pull request,
# the nightly promotion) never leads with it (spec_problems()). Leo, 2026-11-21: "i just am like fundamentally
# opposed to paying for ci when i exist".
OWNED_GCP_LINUX = frozenset(pr_runner_pool.OWNED_GCP_LINUX)


def owned_gcp(label: object) -> bool:
    """The owned GCP Linux pool's label (OWNED_GCP_LINUX)."""
    return isinstance(label, str) and label in OWNED_GCP_LINUX


# The Freestyle Linux rung's label (pr_runner_pool.OWNED_FREESTYLE_LINUX): an 8 vCPU Freestyle VM per queued
# same-repository job. Blacksmith's runners never take it. It follows the owned GCP lead in an x64 pool whose jobs
# need no fresh machine and fit 8 vCPU, with a Blacksmith x64 member after both (spec_problems()): a full GCP pool
# moves to Freestyle, and a full Freestyle rung moves to Blacksmith (label_evidence()'s full mark). GCP and
# Freestyle form the pool's owned prefix in either order, each at most once; .github/runners.json puts GCP first
# because the same jobs took 9.4 min a run on Freestyle against 5.0 on GCP (2026-11-25/26, its linux pool's why). Leo, 2026-11-19: "We still keep
# Blacksmith sometimes, but stop fucking relying on it. We can't rely on it. [...] I don't know why you guys are
# fixated on GCP when we literally have the partnership with Freestyle. We could use Freestyle. [...] So we should
# just be able to size them accordingly."
OWNED_FREESTYLE_LINUX = frozenset(pr_runner_pool.OWNED_FREESTYLE_LINUX)


def owned_freestyle(label: object) -> bool:
    """The Freestyle Linux rung's label (OWNED_FREESTYLE_LINUX)."""
    return isinstance(label, str) and label in OWNED_FREESTYLE_LINUX


def per_job(label: object) -> bool:
    """An owned label whose runners register one per queued job (Freestyle, the owned Mac fleet Linux VMs)."""
    return owned_ephemeral(label) or owned_freestyle(label)


def persistent(label: object) -> bool:
    """An owned label whose runners stand registered, so its online count shows whether it can take a job."""
    return owned_gcp(label) or label in PERSISTENT_LINUX_POOL_LABELS or sized_owned(label)


def sized_owned(label: object) -> bool:
    """A sized owned Linux label (pr_runner_pool.OWNED_SIZED_LINUX, cmux-linux-16vcpu): a pool may name it, but only
    while a runner is online on it. The janitor's roster lists it once any runner carries it, so a label the
    roster read does not list has none (owned_readings())."""
    return isinstance(label, str) and bool(pr_runner_pool.OWNED_SIZED_LINUX.fullmatch(label))


def owned_lead(label: object) -> bool:
    """An owned Linux label a pool may lead with: the Mac fleet's VMs (owned_ephemeral()), the Freestyle rung
    (owned_freestyle()) or the GCP pool (owned_gcp()), the last two in either order. None has a size or is probed; a full one overflows."""
    return owned_ephemeral(label) or owned_gcp(label) or owned_freestyle(label)


def owned_prefix(listed: Sequence[object]) -> list[str]:
    """A pool's leading owned x64 members (the GCP lead, the Freestyle rung), which the outage override keeps first."""
    lead: list[str] = []
    for member in listed:
        if not (owned_gcp(member) or owned_freestyle(member)):
            break
        lead.append(str(member))
    return lead


# A pool name is lower case with underscores (read as fromJSON(vars.RUNNER_POOLS).name), or a cmux-need-* trait label
# (read as fromJSON(vars.RUNNER_POOLS)['cmux-need-mac26-6c']): the need names the job's shape, the pool its carrier.
KEY = re.compile(r"^(?:[a-z][a-z0-9_]*|cmux-need-[a-z0-9]+(?:-[a-z0-9]+)*)$")
# The retired outage override. cmux#45710 (2026-11-17) let CI_LINUX_HOSTED_RUNNER put GitHub-hosted Ubuntu first in
# every x64 Linux pool during a Blacksmith outage. It stayed set: on 2026-11-19 14:00-20:10Z about 2,470 cmux jobs ran on
# GitHub-hosted runners (the timing feed), median queue about 5.9 h. Leo, 2026-11-19: "Like, why the
# f*** do you keep having the f***ing GitHub hosted runners? F*** GitHub." No pool leads with a GitHub-hosted label
# any more: the variable is ignored when routing, and `--check` (ci-repo-variables.yml, every 15 minutes) fails while
# it is set, so a stale one is red within the quarter hour. Outage capacity is an owned rung (GCP lane runners,
# Freestyle, the Mac Linux VMs) declared as a pool member, never GitHub.
HOSTED_OVERRIDE = "CI_LINUX_HOSTED_RUNNER"
X64_UBUNTU = TierAware(r"^(?:blacksmith-\d+vcpu-ubuntu-\d+|nscloud-ubuntu-\d+\.\d+-amd64-\d+x\d+)$")


def iso(moment: dt.datetime) -> str:
    return moment.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_time(value: object) -> dt.datetime | None:
    """An ISO 8601 time with a zone; None for anything else (a naive time included)."""
    if not isinstance(value, str) or not value:
        return None
    try:
        moment = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return moment if moment.tzinfo is not None else None


# NEED CLASS MEMBERS (RFD 0185 section 5.3): a member may be a label array, e.g. ["cmux-mac", "cmux-s"], so a need
# class's runs-on reads `fromJSON(vars.RUNNER_POOLS || '{}').mac_s || fromJSON('["cmux-mac","cmux-s"]')`. Inside the
# writer it is one string, its words joined by WORD_JOIN (member_key()), so every per-label table works on it as
# before; render() writes it back as the array a runs-on takes (hq's hq_runner_pools.py holds the same rule). Leo,
# 2026-12-06: "Stop having the Glaeda labels; we're retiring them in favour of better easier ones".
WORD_JOIN = "+"


def member_key(member: object) -> str | None:
    """A label as is, a label array as its words joined by WORD_JOIN, else None (empty, a non-string or repeated
    word, a word holding WORD_JOIN)."""
    if isinstance(member, str):
        return member
    if (isinstance(member, list) and member and len(set(member)) == len(member)
            and all(isinstance(w, str) and w.strip() and WORD_JOIN not in w for w in member)):
        return member[0] if len(member) == 1 else WORD_JOIN.join(member)
    return None


def composite(label: object) -> bool:
    return isinstance(label, str) and WORD_JOIN in label


def load_pools(path: Path = RUNNERS, env: Mapping[str, str] | None = None) -> dict[str, dict[str, Any]]:
    """The declared pools. `env` is accepted for older callers and changes nothing: no variable adds a member."""
    del env
    pools = json.loads(path.read_text(encoding="utf-8"))["pools"]
    pools = {name: spec for name, spec in pools.items() if not name.startswith("$")}
    for name, spec in pools.items():
        keys = [member_key(m) for m in spec.get("members") or ()]
        if None in keys:
            raise ValueError(f"pools.{name} lists a member that is neither a label nor an array of distinct labels")
        spec["members"] = keys
    return pools


def members(spec: Mapping[str, Any]) -> list[str]:
    return list(dict.fromkeys(key for key in map(member_key, spec["members"]) if key is not None))


X64_SIZE = TierAware(r"^blacksmith-(\d+)vcpu-(ubuntu-\d+)$")


def x64_vcpu(label: str) -> int:
    """An x64 sponsor label's vCPU (Blacksmith or Namespace), else 0."""
    match = X64_SIZE.match(label) or NAMESPACE_LINUX.match(label)
    return int(match.group(1)) if match else 0


# A pool whose first member is this large runs memory-bound work (fat-LTO release compiles, large suites) and
# declares min_vcpu, the smallest size its jobs fit in (spec_problems()).
MEMORY_FLOOR_REQUIRED_FROM = 16


def memory_floor(spec: Mapping[str, Any]) -> int:
    """The smallest x64 size, in vCPU, a pool's jobs fit in (its `min_vcpu`), else 0: no floor.

    Blacksmith gives 4 GB per vCPU, so the size is also the memory. On 2026-11-18 the release valve moved linux_16
    (the fat-LTO cmux-tui release compile, cmux-tui-build-package.yml) to 4 and then 2 vCPU: rustc on acpmux was
    SIGKILLed out of memory (run 44289517882, jobs 134784646044 and 134784646088 on blacksmith-4vcpu-ubuntu-2404),
    the next 12 feat-cmux-next tree builds failed the same way on 2 vCPU, no tree published, and NEXT nightlies
    44293483500 and 44283774674 failed at "Bundle the cmux-tui client". A job waiting for a size it fits in is late;
    one sent below it is certain to fail."""
    value = spec.get("min_vcpu", 0)
    return value if isinstance(value, int) and not isinstance(value, bool) and value > 0 else 0


def allowed(spec: Mapping[str, Any], pools: Mapping[str, Mapping[str, Any]]) -> list[str]:
    """Every label RUNNER_POOLS may hold for a pool: its declared members, nothing else. A size outside them may be
    too small for the pool's jobs: a busy size makes a job slower, a too-small one makes it fail (rustc OOM on
    2 vCPU, 2026-11-18)."""
    return members(spec)


def spec_problems(pools: Mapping[str, Mapping[str, Any]]) -> list[str]:
    """What is wrong with the declared pools (tests/test_ci_runner_pools.py)."""
    found = []
    for name, spec in pools.items():
        where = f"pools.{name}"
        if not KEY.match(name):
            found.append(f"{where}: a pool name is lower case with underscores, so fromJSON(...).{name} reads it, "
                         "or a cmux-need-* label, read as fromJSON(...)['cmux-need-...']")
        listed = spec.get("members")
        if not isinstance(listed, list) or not listed or not all(isinstance(m, str) and m for m in listed):
            found.append(f"{where}: members is a non-empty list of labels")
            continue
        if not str(spec.get("why", "")).strip():
            found.append(f"{where}: says why (what work it runs)")
        for member in listed:
            if HOSTED.match(member):
                if not spec.get("hosted"):
                    found.append(f"{where}: {member} is GitHub-hosted, which is not in the runner set")
            elif owned_ephemeral(member):
                if member != listed[0] or not any(EPHEMERAL.match(other) for other in listed[1:]):
                    found.append(f"{where}: {member} is an owned Linux VM label; it may only lead a pool, with a "
                                 "Blacksmith member after it to overflow to (OWNED_EPHEMERAL_LINUX)")
            elif owned_gcp(member):
                at = listed.index(member)
                if not all(owned_freestyle(other) for other in listed[:at]) \
                        or not any(X64_SIZE.match(other) for other in listed[at + 1:]):
                    found.append(f"{where}: {member} is the owned GCP Linux label; it may only lead an x64 pool or "
                                 "follow its Freestyle lead, with a Blacksmith x64 member after it to overflow to "
                                 "(OWNED_GCP_LINUX)")
                if spec.get("ephemeral_only"):
                    found.append(f"{where}: {member} is the owned GCP Linux label, whose persistent runners take it "
                                 "too; an ephemeral_only pool's jobs need a fresh machine (OWNED_GCP_LINUX)")
            elif owned_freestyle(member):
                at = listed.index(member)
                if not all(owned_gcp(other) for other in listed[:at]) \
                        or not any(X64_SIZE.match(other) for other in listed[at + 1:]):
                    found.append(f"{where}: {member} is the Freestyle Linux label; it may only lead an x64 pool or "
                                 "follow its owned GCP lead, with a Blacksmith x64 member after it to overflow to "
                                 "(OWNED_FREESTYLE_LINUX)")
                if spec.get("ephemeral_only"):
                    found.append(f"{where}: {member} is the Freestyle Linux label, whose VMs keep their disk between "
                                 "jobs; an ephemeral_only pool's jobs need a fresh machine (OWNED_FREESTYLE_LINUX)")
            elif namespace(member):
                if not any(X64_SIZE.match(other) for other in listed if other != member):
                    found.append(f"{where}: {member} is a Namespace label; pair it with a Blacksmith x64 member so "
                                 "both sponsors back the pool (NAMESPACE_LINUX)")
            elif TIER_LINUX.fullmatch(member):
                if spec.get("ephemeral_only"):
                    found.append(f"{where}: {member} identifies a size; an ephemeral_only pool's jobs "
                                 "need a fresh machine")
            elif not EPHEMERAL.match(member):
                found.append(f"{where}: {member} is not an ephemeral Blacksmith label; owned Macs come only "
                             "through a picker, never a pool")
        least = memory_floor(spec)
        if "min_vcpu" in spec and not least:
            found.append(f"{where}: min_vcpu is a positive whole number of vCPU")
        first = X64_SIZE.match(listed[0])
        if first and int(first.group(1)) >= MEMORY_FLOOR_REQUIRED_FROM and not least:
            found.append(f"{where}: a pool led by {first.group(1)} vCPU declares min_vcpu, the smallest size its jobs fit "
                         "in, so nothing sends them below it (memory_floor())")
        for member in listed:
            size = x64_vcpu(member)
            if least and size and size < least:
                found.append(f"{where}: {member} is below its min_vcpu ({least}); the pool's jobs do not fit there")
        if "ephemeral_only" in spec and not isinstance(spec["ephemeral_only"], bool):
            found.append(f"{where}: ephemeral_only is true or false")
        if spec.get("hosted") and not str(spec.get("hosted_why", "")).strip():
            found.append(f"{where}: a hosted pool names why it cannot run on the set (hosted_why)")
        grows = grows_before_shrinking([member for member in listed if not owned_lead(member) and not namespace(member)])
        if grows:
            found.append(f"{where}: lists {grows} after a larger failover or out of size order; Blacksmith caps the org on vCPUs at "
                         "once, so a stalled size moves down first (list smaller sizes, largest first, before larger)")
    return found


def grows_before_shrinking(listed: Sequence[str]) -> str | None:
    """The member out of order in a Blacksmith Linux pool's failovers, else None.

    Blacksmith caps the org on vCPUs running at once, not per size, so when one size queues while the others start
    the cap is what binds, and moving its jobs to a bigger size fills the cap faster: on 2026-11-17 (00:00-00:48Z)
    32 vCPU started 1 of 282 jobs, 16 vCPU 5 of 63 and 4 vCPU 47 of 209, while linux_16 failed over to 32 vCPU. So a
    pool's failovers go down in size first (the largest smaller size first), and only then up."""
    sizes = [LINUX_SIZE.match(label) for label in listed]
    if len(listed) < 2 or not all(sizes) or len({match.group(2) for match in sizes}) != 1:
        return None
    first = int(sizes[0].group(1))
    larger_seen: str | None = None
    previous = first
    for label, match in zip(listed[1:], sizes[1:]):
        size = int(match.group(1))
        if size > first:
            larger_seen = larger_seen or label
        elif larger_seen is not None or size > previous:
            return label
        else:
            previous = size
    return None


def parse_value(raw: str | None, pools: Mapping[str, Mapping[str, Any]]) -> tuple[dict[str, Any], list[str]]:
    """The usable part of a RUNNER_POOLS value, and why any of it was dropped.

    A pool naming a label that is not its member, a `_dead` that is not an object of label ->
    zoned time, or a value that is not a JSON object is dropped, and reconcile() fills it again
    from the declared members: a malformed variable is repaired, never crashed on.
    """
    if not (raw or "").strip():
        return {}, []
    try:
        value = json.loads(str(raw))
    except ValueError as error:
        return {}, [f"{VARIABLE} is not JSON ({error}); rewriting it from .github/runners.json"]
    if not isinstance(value, dict):
        return {}, [f"{VARIABLE} is not a JSON object; rewriting it from .github/runners.json"]
    clean: dict[str, Any] = {}
    dropped: list[str] = []
    for name, spec in pools.items():
        if name not in value:
            continue
        if member_key(value[name]) is not None and member_key(value[name]) in allowed(spec, pools):
            clean[name] = member_key(value[name])
        else:
            dropped.append(f"{VARIABLE}.{name}={value[name]!r} is not a member of "
                           f"pools.{name}; reset")
    marks = value.get(DEAD_KEY, {})
    if isinstance(marks, dict):
        good = {label: since for label, since in marks.items()
                if isinstance(label, str) and parse_time(since) is not None}
        if len(good) != len(marks):
            dropped.append(f"{VARIABLE}.{DEAD_KEY} holds entries that are not label -> zoned time; dropped")
        clean[DEAD_KEY] = good
    else:
        dropped.append(f"{VARIABLE}.{DEAD_KEY} is not an object; reset")
    if isinstance(value.get(UPDATED_KEY), str) and parse_time(value[UPDATED_KEY]) is not None:
        clean[UPDATED_KEY] = value[UPDATED_KEY]
    served = value.get(SERVED_KEY)
    if served is not None:
        good = {label: since for label, since in (served.items() if isinstance(served, dict) else ())
                if owned_ephemeral(label) and parse_time(since) is not None}
        if not isinstance(served, dict) or len(good) != len(served):
            dropped.append(f"{VARIABLE}.{SERVED_KEY} holds entries that are not owned Linux VM label -> zoned time; "
                           "dropped")
        if good:
            clean[SERVED_KEY] = dict(sorted(good.items()))
    for key in (LAST_START_KEY, PROOF_WAIT_KEY):
        record = value.get(key)
        if record is None:
            continue
        good = {label: since for label, since in (record.items() if isinstance(record, dict) else ())
                if per_job(label) and parse_time(since) is not None}
        if not isinstance(record, dict) or len(good) != len(record):
            dropped.append(f"{VARIABLE}.{key} holds entries that are not per-job owned label -> zoned time; dropped")
        if good:
            clean[key] = dict(sorted(good.items()))
    slow = value.get(SLOW_KEY)
    if slow is not None:
        good = {label: since for label, since in (slow.items() if isinstance(slow, dict) else ())
                if isinstance(label, str) and SLOW_SPILL.match(label) and parse_time(since) is not None}
        if not isinstance(slow, dict) or len(good) != len(slow):
            dropped.append(f"{VARIABLE}.{SLOW_KEY} holds entries that are not Blacksmith macOS or Linux label -> zoned time; "
                           "dropped")
        if good:
            clean[SLOW_KEY] = dict(sorted(good.items()))
    homes = value.get(RAW_HOME_KEY)
    if homes is not None:
        good = {name: {"home": entry["home"], "to": entry["to"]}
                for name, entry in (homes.items() if isinstance(homes, dict) else ())
                if name in RAW_LABEL_VARS and isinstance(entry, dict)
                and all(isinstance(entry.get(key), str) and BLACKSMITH_LINUX.match(entry[key])
                        for key in ("home", "to"))}
        if not isinstance(homes, dict) or len(good) != len(homes):
            dropped.append(f"{VARIABLE}.{RAW_HOME_KEY} holds entries that are not VARIABLE -> "
                           "{home, to} Blacksmith Linux labels; dropped")
        if good:
            clean[RAW_HOME_KEY] = dict(sorted(good.items()))
    return clean, dropped


def value_problems(value: Mapping[str, Any], pools: Mapping[str, Mapping[str, Any]]) -> list[str]:
    """Why a RUNNER_POOLS value would misroute a job: a missing pool, or a label that is not one of its declared
    members (allowed())."""
    found = []
    for name, spec in sorted(pools.items()):
        label = member_key(value.get(name))
        if not isinstance(label, str) or not label:
            found.append(f"{VARIABLE} has no {name}: every job reading fromJSON(vars.{VARIABLE}).{name} fails")
        elif label not in allowed(spec, pools):
            found.append(f"{VARIABLE}.{name}={label!r} is not a member of pools.{name} "
                         f"({', '.join(allowed(spec, pools))})")
    return found


def switch_owned(record: str | None) -> frozenset[str] | None:
    """The MIRRORS variables the overflow switch's record says it changed (and so puts back), or None for all.

    No record: none. A record whose `changed` cannot be read: all of them, as before, so an unreadable
    record never lets this script race the switch. Otherwise only the variables `changed` names. On
    2026-11-01 the record (set 04:23Z) changed only macOS variables, yet any record stopped the mirror,
    so LINUX_RUNNER stayed on blacksmith-32vcpu-ubuntu-2404 after RUNNER_POOLS marked it dead at 05:30Z
    and moved the linux pool to 16 vCPU; about 1,900 jobs sat queued on the dead size.
    """
    if not (record or "").strip():
        return frozenset()
    try:
        changed = json.loads(str(record)).get("changed")
    except (ValueError, AttributeError):
        return None
    if not isinstance(changed, dict):
        return None
    return frozenset(name for name in (*MIRRORS, *RAW_LABEL_VARS) if name in changed)


def mirror_target(value: Mapping[str, Any], pools: Mapping[str, Mapping[str, Any]] | None, pool: str) -> str | None:
    """The label a MIRRORS variable takes for `pool`: its live member, or while that is an owned lead (owned_lead()),
    its first Blacksmith member with no dead mark (else its first Blacksmith member).

    About 250 runs-on read `vars.LINUX_RUNNER || ...` with no fork or fresh-machine check of their own (release and
    write-token jobs among them), so the variable stays on a Blacksmith label while the pool itself leads with ours."""
    want = value.get(pool)
    if not owned_lead(want):
        return want if isinstance(want, str) else None
    if not pools or pool not in pools:
        return None
    dead = set(value.get(DEAD_KEY) or {})
    paid = [label for label in members(pools[pool]) if not owned_lead(label)]
    return next((label for label in paid if label not in dead), next(iter(paid), None))


def mirror_writes(value: Mapping[str, Any], live: Mapping[str, str | None], *,
                  record: str | None, pools: Mapping[str, Mapping[str, Any]] | None = None) -> list[tuple[str, str]]:
    """(variable, label) for each MIRRORS variable that does not hold its pool's live member.

    Not a variable the overflow switch's record changed (switch_owned()): the switch moved it and puts
    it back. A variable is moved only when it is unset or holds a Blacksmith, capacity-tier, or GitHub-hosted label; any other value is
    a deliberate choice, left alone here and named by --check (mirror_problems()).
    """
    owned = switch_owned(record)
    if owned is None:
        return []
    writes = []
    for name, pool in MIRRORS.items():
        if name in owned:
            continue
        want = mirror_target(value, pools, pool)
        current = (live.get(name) or "").strip()
        if not isinstance(want, str) or not want or current == want:
            continue
        # A GitHub-hosted label (the retired outage override's footprint, HOSTED_OVERRIDE) follows the pool back to
        # the managed pool; an owned runner someone set by hand stays.
        if current and name not in MANAGED_MIRRORS and not (EPHEMERAL.match(current) or TIER_LINUX.fullmatch(current) or HOSTED.match(current)):
            continue
        writes.append((name, want))
    writes += [(name, target) for name, target, _current, _why in raw_writes(value, live, owned=owned)]
    return writes


def raw_substitute(label: str, dead: Iterable[str], pools: Mapping[str, Mapping[str, Any]], least: int = 0) -> str | None:
    """The live Blacksmith Linux pool label a RAW_LABEL_VARS variable takes while `label` is dead: a member of a pool
    that declares `label` (so the same arch, and a size that pool's jobs were declared to fit), the largest size at
    most `label`'s, else the smallest larger one, never below `least` vCPU (RAW_LABEL_MIN_VCPU). None when no such
    member is live: the variable stays, as a pool with every member dead keeps its first member, rather than move a
    32 vCPU build onto 2 vCPU (2026-11-18)."""
    match = BLACKSMITH_LINUX.match(label)
    if not match:
        return None
    size, image, dead = int(match.group(1)), match.group(2), set(dead)
    sizes: dict[str, int] = {}
    for spec in pools.values():
        if label not in members(spec):
            continue
        for member in members(spec):
            other = BLACKSMITH_LINUX.match(member)
            if other and other.group(2) == image and member != label and member not in dead \
                    and int(other.group(1)) >= least:
                sizes[member] = int(other.group(1))
    down = sorted((name for name, n in sizes.items() if n <= size), key=lambda name: -sizes[name])
    up = sorted((name for name, n in sizes.items() if n > size), key=lambda name: sizes[name])
    return next(iter([*down, *up]), None)


def raw_homes(previous: Mapping[str, Mapping[str, str]], live: Mapping[str, str | None], dead: Iterable[str],
              pools: Mapping[str, Mapping[str, Any]], *, owned: frozenset[str]) -> tuple[dict[str, dict[str, str]],
                                                                                         list[str]]:
    """The next RUNNER_POOLS `_raw_home` (VARIABLE -> {home, to}) and a line per change.

    A RAW_LABEL_VARS variable on a Blacksmith Linux pool label `_dead` names gets an entry: `home`, the label it
    held, and `to`, the live size it moves to (raw_substitute()). The entry stays while the variable holds `home`,
    `to` or another dead label; raw_writes() points it at `to` while `home` is dead and back at `home` after. Once
    it holds `home` again with `home` live, the entry goes. A variable set by hand to anything else loses its entry
    and is left alone, as is one this pass could not read or the overflow switch's record names (`owned`)."""
    dead = set(dead)
    known = {label for spec in pools.values() for label in members(spec) if BLACKSMITH_LINUX.match(label)}
    homes: dict[str, dict[str, str]] = {}
    lines: list[str] = []
    for name in RAW_LABEL_VARS:
        entry = previous.get(name)
        if name not in live or name in owned:
            if entry:
                homes[name] = dict(entry)
            continue
        current = (live.get(name) or "").strip()
        size = BLACKSMITH_LINUX.match(current)
        below_floor = bool(size) and int(size.group(1)) < RAW_LABEL_MIN_VCPU.get(name, 0)
        if entry and current not in (entry["home"], entry["to"]) and current not in dead and not below_floor:
            lines.append(f"{name}={current or 'unset'} was set by hand after it moved off {entry['home']}; "
                         "it stays as set")
            entry = None
        if entry is None:
            if current not in known or current not in dead:
                continue
            to = raw_substitute(current, dead, pools, RAW_LABEL_MIN_VCPU.get(name, 0))
            if to is None:
                lines.append(f"{name}={current} is dead and no other size of its image is live; it stays")
                continue
            homes[name] = {"home": current, "to": to}
            continue
        home = entry["home"]
        if home not in dead and current == home:
            lines.append(f"{name} is back on {home}")
            continue
        to = entry["to"]
        least = RAW_LABEL_MIN_VCPU.get(name, 0)
        size = BLACKSMITH_LINUX.match(to)
        if size and int(size.group(1)) < least:
            # Moved below its floor (before RAW_LABEL_MIN_VCPU): an allowed live size, else back home to wait.
            to = raw_substitute(home, dead, pools, least) or home
            lines.append(f"{name}: {entry['to']} is below its {least} vCPU floor; it moves to {to}")
        elif home in dead and to in dead:
            to = raw_substitute(home, dead, pools, least) or to
        homes[name] = {"home": home, "to": to}
    return dict(sorted(homes.items())), lines


def raw_writes(value: Mapping[str, Any], live: Mapping[str, str | None], *,
               owned: frozenset[str]) -> list[tuple[str, str, str, str]]:
    """(variable, label, current, why) for each `_raw_home` entry (raw_homes()) whose variable does not hold its
    target: `to` while `home` is dead, `home` once it is not. Only a variable this pass read, the switch's record
    does not name, and that still holds `home`, `to` or a dead label (else it was set by hand) moves."""
    dead = set(value.get(DEAD_KEY) or {})
    found = []
    for name, entry in sorted((value.get(RAW_HOME_KEY) or {}).items()):
        if name in owned or name not in live:
            continue
        current = (live.get(name) or "").strip()
        size = BLACKSMITH_LINUX.match(current)
        below_floor = bool(size) and int(size.group(1)) < RAW_LABEL_MIN_VCPU.get(name, 0)
        if current not in (entry["home"], entry["to"]) and current not in dead and not below_floor:
            continue
        if entry["home"] in dead:
            target, why = entry["to"], f"{entry['home']} is dead"
        else:
            target, why = entry["home"], f"{entry['home']} takes jobs again"
        # `to` is `home` when no size at or above the variable's floor is live: it waits there, dead or not.
        if current != target and (target not in dead or target == entry["home"]):
            found.append((name, target, current, why))
    return found


def mirror_problems(live: Mapping[str, str | None], pools: Mapping[str, Mapping[str, Any]], *,
                    record: str | None) -> list[str]:
    """Why a MIRRORS variable misroutes its jobs: it names no member of its pool (and the switch did not move it)."""
    owned = switch_owned(record)
    if owned is None:
        return []
    found = []
    for name, pool in MIRRORS.items():
        if name in owned:
            continue
        current = (live.get(name) or "").strip()
        allowed_labels = allowed(pools[pool], pools) if pool in pools else []
        # The persistent pool, set by hand on purpose (Leo, 2026-11-21 00:38Z: "just... accept all labels"): it
        # serves every x64 Linux label, so nothing waits on it; not a pools.linux member, so the writer never
        # routes the pool's own readers there.
        if current not in allowed_labels and current not in PERSISTENT_LINUX_POOL_LABELS:
            found.append(f"{name}={current or 'unset'} is not a member of pools.{pool} "
                         f"({', '.join(allowed_labels)}): "
                         f"every `vars.{name} || ...` runs-on waits on it; runner_pools.py writes the live member")
    return found


def _labels(joined: object) -> set[str]:
    """A label set as the janitor writes it: joined with "," (dead_labels) or "+" (fleet keys)."""
    if not isinstance(joined, str):
        return set()
    return {part.strip() for part in re.split(r"[,+]", joined) if part.strip()}


def started_nothing_while_queued(snapshot: Mapping[str, Any], label: str, load: Mapping[str, Any],
                                 oldest_minutes: float, generated: dt.datetime) -> bool:
    """Whether a stalled label (its oldest queued job waited BLACKSMITH_STALL_MINUTES) is dead, not busy:
    nothing runs on it, and the janitor's `label_started` map shows no start since that job began to wait.

    A Blacksmith queue is not first in, first out, so a long wait alone proves nothing: on 2026-11-08
    blacksmith-6vcpu-macos-15 started four jobs of run 42503576472 at 17:28-17:31Z (one still running) and
    was marked dead at 17:34:13Z, because other jobs had queued there for more than 10 minutes. A snapshot
    without `label_started` (an older janitor) proves nothing either: no mark."""
    starts = snapshot.get(LABEL_STARTED_KEY)
    if not isinstance(starts, Mapping):
        return False
    try:
        if int(load.get("running") or 0) > 0:
            return False
    except (TypeError, ValueError):
        return False
    started = parse_time(starts.get(label))
    return started is None or (generated - started).total_seconds() / 60 >= oldest_minutes


# The idle runners an owned label keeps as headroom: more than this many idle beside a stalled queue and the label is
# not full (label_evidence()). A few idle runners are a reading's noise (one finishing its job, one about to take the
# next); hundreds are room the queue is not using. Leo, 2026-11-19, on Blacksmith: "stop ... relying on it".
OWNED_IDLE_HEADROOM = 4
# How long a job may wait on an owned lead (owned_lead()) before its pools overflow to the members after it. First the
# Freestyle rung's alone (it moved to the owned GCP label after it): the Blacksmith cutoff
# (simple_pool_picker.BLACKSMITH_STALL_MINUTES, 10) held Freestyle-led pools on a rung that started nothing for ten
# minutes or more, while the GCP pool behind it starts a job in seconds: 2026-11-26 19:40-20:30Z, 19 jobs started on
# cmux-freestyle-linux-x64 at p50 3.9 min and p95 13.7 min, and 20 still waited at 20:35Z, the oldest 28 min, 16 of
# them in this repository (cmux-next.yml fast tier (cargo) x7). Every Linux job should start within 2 min (cmuxterm-hq
# goals/ci-linux-on-pool.md), the bound cmuxterm-hq's own Freestyle pool overflows at
# (cmuxterm-hq#29236). Leo, 2026-11-19: "We still keep Blacksmith sometimes, but stop fucking relying on it."
# The owned GCP label and the Mac fleet's VMs kept the Blacksmith cutoff (10 min) until 2026-12-06, so a job past the
# 2 min goal there could wait up to 10 min before its pool overflowed. Leo, 2026-12-06: "can blacksmith/namespace
# help? can better utilization help. never accept these waits at face value, this goes for everybody". The fresh
# CI_FLEET_GATES reading (gates_queues(), its "labels" rows) clears a mark the older snapshot set, so a wait the
# snapshot saw that already drained does not hold a pool on Blacksmith.
OWNED_STALL_MINUTES = 2
# Owned labels whose queue is read as their lead's (gates_queues(), a "queues" row cmuxterm-hq's ci_dash writes for each,
# FLEET_GATES_QUEUE_LABELS): the lead's pools name the lead, the jobs name the sibling. linux_32 names
# cmux-fleet-linux-x64 and cmux-tui-artifacts.yml's `linux_fat_runner` turns that into cmux-owned-build-x64, which no
# pool names, so a queue there never moved the pool and every cmux-tui tree waited (docs/handbook/
# owned-job-waits-unrescued.md, 2026-12-09, NIGHTLY unpublished from 11:53Z).
LEAD_SIBLINGS = {"cmux-fleet-linux-x64": ("cmux-owned-build-x64",)}


def owned_stalled(label: str, queued: int, oldest: float) -> bool:
    """Whether an owned lead's queue waited its cutoff, OWNED_STALL_MINUTES: the 2 min Linux start goal."""
    return owned_lead(label) and queued > 0 and oldest >= OWNED_STALL_MINUTES


# cmuxterm-hq's ci_dash writes cmux's CI_FLEET_GATES every 60-120 s from GitHub's live webhook queue, and since
# cmuxterm-hq#30170 it carries the Freestyle rung's queue under a top-level "queues" (label -> queued and
# oldest_queued_s; never under "labels", whose reader is the queue janitor's and owns those). The janitor's snapshot
# is 10-20 min old by the time a pass reads it, so with it alone a Freestyle wait was seen past its 2 min cutoff
# 10-20 min late, and every Freestyle-led pool kept sending jobs to a full rung meanwhile (2026-11-26 19:40-20:30Z:
# p95 13.7 min). A reading older than this decides nothing: the staleness bound CI_FLEET_GATES' readers use.
FLEET_GATES_VARIABLE = "CI_FLEET_GATES"
FLEET_GATES_MAX_AGE = dt.timedelta(minutes=5)


def gates_queues(gates: Mapping[str, Any] | None, *, now: dt.datetime
                 ) -> tuple[dt.datetime | None, dict[str, tuple[int, float]]]:
    """(as_of, owned lead label -> (queued, oldest minutes)) from a fresh CI_FLEET_GATES reading's "labels" and
    "queues", else (None, {}). Only owned leads (owned_lead()) are kept: a Blacksmith size's wait means nothing
    without its starts."""
    if not isinstance(gates, Mapping):
        return None, {}
    as_of = parse_time(gates.get("as_of"))
    queues = gates.get("queues")
    if as_of is None or not isinstance(queues, Mapping) or \
            not (dt.timedelta(minutes=-1) <= now - as_of <= FLEET_GATES_MAX_AGE):
        return None, {}
    found: dict[str, tuple[int, float]] = {}
    # "labels" carries the owned GCP label and the Mac fleet's VM labels from the same live queue; a "queues" row for
    # the same label replaces it.
    labels = gates.get("labels")
    for rows in (labels if isinstance(labels, Mapping) else {}, queues):
        for label, row in rows.items():
            if not (isinstance(label, str) and owned_lead(label) and isinstance(row, Mapping)):
                continue
            try:
                found[label] = (int(row.get("queued") or 0), float(row.get("oldest_queued_s") or 0) / 60)
                # More idle runners than OWNED_IDLE_HEADROOM beside the wait: the waiting jobs are ones these
                # runners do not take, so the label is not full (label_evidence()'s snapshot rule).
                if int(row.get("listening") or 0) > OWNED_IDLE_HEADROOM:
                    found[label] = (0, 0.0)
            except (TypeError, ValueError):
                continue
    # A sibling's wait is its lead's wait (LEAD_SIBLINGS): the fat legs name a label the pools do not, so judging the
    # lead alone read a full fleet as free (2026-12-09: 3 cmux-tui legs queued 100+ min on cmux-owned-build-x64 while
    # linux_32 kept naming cmux-fleet-linux-x64).
    for lead, siblings in LEAD_SIBLINGS.items():
        for sibling in siblings:
            row = queues.get(sibling)
            if not isinstance(row, Mapping):
                continue
            try:
                waiting, oldest = int(row.get("queued") or 0), float(row.get("oldest_queued_s") or 0) / 60
            except (TypeError, ValueError):
                continue
            if waiting > 0:
                before = found.get(lead, (0, 0.0))
                found[lead] = (before[0] + waiting, max(before[1], oldest))
    return as_of, found


# The share of the Freestyle rung's started jobs that ended cancelled (GitHub reports a job's own timeout-minutes as
# cancelled) above which the rung is marked dead, once at least CUT_MIN_FINISHED of them finished in the window.
# cmuxterm-hq's ci_dash counts them beside the rung's queue in CI_FLEET_GATES ("queues" row: finished,
# cancelled_after_start, window_s; ci_dash.pool_cuts(), every fsr-* runner whatever label its job asked), the way
# build-fleet/data/ci_per_pr.py counts useless runner-hours. 2026-11-26 06Z..11-27 06Z: 989 runner-h/day were
# cancelled after start, 295 h of it on fsr-* runners, 720 of 2,943 jobs (24%); cmux-next fast tier (cargo) there:
# 5 success / 255 cancelled / 127 failure of 387, at its 30 min timeout (median 14 min on cmux-runner-pool-*). The GCP
# pool's runners cancelled 2.1% (564 of 27,379, the 4 h to 11-27 09:1xZ, superseded pushes mostly), Freestyle 10.5% in
# those 4 h once the 08:31Z queue-wait mark had moved the pools off it. Nothing marked the rung dead for its jobs timing
# out, only a queue wait did. Leo: "fix that today, not in a writeup". The mark is label_evidence()'s full mark: a
# start does not clear it, it renews while the share holds, and it expires DEAD_TTL after the share falls.
CUT_SHARE_DEAD = 0.15
CUT_MIN_FINISHED = 40


def cut_share_dead(gates: Mapping[str, Any] | None, *, now: dt.datetime) -> dict[str, str]:
    """owned lead label -> why, for each "queues" row of a fresh CI_FLEET_GATES reading (gates_queues()'s freshness) that
    shows at least CUT_MIN_FINISHED finished jobs of which at least CUT_SHARE_DEAD ended cancelled after start."""
    if gates_queues(gates, now=now)[0] is None:
        return {}
    found: dict[str, str] = {}
    for label, row in (gates.get("queues") or {}).items():
        if not (isinstance(label, str) and owned_lead(label) and isinstance(row, Mapping)):
            continue
        try:
            finished = int(row.get("finished") or 0)
            cut = int(row.get("cancelled_after_start") or 0)
            window = int(row.get("window_s") or 0)
        except (TypeError, ValueError):
            continue
        if finished >= CUT_MIN_FINISHED and 0 <= cut <= finished and cut >= CUT_SHARE_DEAD * finished:
            found[label] = (f"{label}: {cut} of {finished} jobs started there in the last {window / 3600:g} h ended "
                            f"cancelled ({100 * cut / finished:.0f}%, mark at {CUT_SHARE_DEAD:.0%}) in "
                            f"{FLEET_GATES_VARIABLE}; dead")
    return found


def _gates(switch: Any, env: Mapping[str, str]) -> Mapping[str, Any] | None:
    """CI_FLEET_GATES: live through the API when a client can read it, else the job's env (as _health())."""
    raw = None
    if switch is not None and hasattr(switch, "get_variable"):
        try:
            raw = switch.get_variable(FLEET_GATES_VARIABLE)
        except Exception as error:  # noqa: BLE001 - no reading only means the snapshot alone decides
            print(f"::warning title=Runner pools::could not read {FLEET_GATES_VARIABLE} ({error}); using the job's value")
    if raw is None:
        raw = env.get(FLEET_GATES_VARIABLE)
    try:
        value = json.loads(raw) if (raw or "").strip() else None
    except ValueError:
        value = None
    return value if isinstance(value, Mapping) else None


# CI_NIGHTLY_NEXT_BUILD_RUNNER names one owned nightly slot label, glaeda-nightly-<class>-xcode-<version>
# (runner_label_policy.nightly_slot_reason(); the nightly workflows' runs-on take it only with that prefix). The
# RAW_LABEL_VARS moves above take only Blacksmith Linux labels, so nothing moved it off a label with no runner left:
# on 2026-12-06 it named glaeda-nightly-std-xcode-27.2, whose one runner was offline, and 9 scheduled nightly canary
# and launch-smoke jobs had waited up to 22 h. Each pass now moves it, once its label has had no runner listening or
# busy while a job waited NIGHTLY_SLOT_DEAD_MINUTES (CI_FLEET_GATES "labels"), to the live nightly slot label of the
# same class: the most idle runners, then the most live ones, then the newest Xcode. It does not move back (Leo: "get
# rid of the old bad labels"). Any other value (unset, a hosted fallback) is left alone, as is one the overflow
# switch's record names.
NIGHTLY_SLOT_LABEL = re.compile(r"^glaeda-nightly-([a-z0-9-]+?)-xcode-(\d+(?:\.\d+)*)$")
NIGHTLY_SLOT_DEAD_MINUTES = 30


def nightly_slot_move(live: Mapping[str, str | None], gates: Mapping[str, Any] | None, *, now: dt.datetime,
                      owned: frozenset[str]) -> tuple[str, str, str, str] | None:
    """(variable, label, current, why) when CI_NIGHTLY_NEXT_BUILD_RUNNER should leave a dead nightly slot label for a
    live one of its class (NIGHTLY_SLOT_LABEL), from a fresh CI_FLEET_GATES reading (gates_queues()'s freshness)."""
    name = runner_label_policy.NIGHTLY_SLOT_VARIABLE
    if name in owned or name not in live:
        return None
    current = (live.get(name) or "").strip()
    shape = NIGHTLY_SLOT_LABEL.match(current)
    if not shape or gates_queues(gates, now=now)[0] is None or not isinstance(gates.get("labels"), Mapping):
        return None

    def count(row: Mapping[str, Any], key: str) -> int:
        try:
            return int(row.get(key) or 0)
        except (TypeError, ValueError):
            return 0

    row = gates["labels"].get(current)
    if not isinstance(row, Mapping) or count(row, "listening") + count(row, "busy") or not count(row, "queued") \
            or count(row, "oldest_queued_s") < NIGHTLY_SLOT_DEAD_MINUTES * 60:
        return None
    best: tuple[tuple[int, int, tuple[int, ...]], str] | None = None
    for label, other in gates["labels"].items():
        match = NIGHTLY_SLOT_LABEL.match(label) if isinstance(label, str) else None
        if not match or label == current or match.group(1) != shape.group(1) or not isinstance(other, Mapping) \
                or runner_label_policy.nightly_slot_reason(label) is not None:
            continue
        idle, running = count(other, "listening"), count(other, "busy")
        if idle + running:
            key = (idle, idle + running, tuple(int(part) for part in match.group(2).split(".")))
            if best is None or key > best[0]:
                best = (key, label)
    waited = (f"no runner listening or busy, {count(row, 'queued')} jobs queued, the oldest "
              f"{count(row, 'oldest_queued_s') // 60} min, in {FLEET_GATES_VARIABLE}")
    if best is None:
        print(f"::warning title=Runner pools::{name}={current}: {waited}, and no other {shape.group(1)} nightly slot "
              "label has a live runner; it stays")
        return None
    return name, best[1], current, f"{current}: {waited}"


def owned_idle(load: Mapping[str, Any]) -> int | None:
    """The idle runners the janitor's roster read (queue_janitor.attach_owned_idle()) shows on an owned label's
    pool entry, or None without a usable reading (an older janitor, no token, a failed read)."""
    idle = load.get("idle")
    return idle if isinstance(idle, int) and not isinstance(idle, bool) and idle >= 0 else None


def label_evidence(health: Mapping[str, Any] | None, snapshot: Mapping[str, Any] | None, *,
                   now: dt.datetime, gates: Mapping[str, Any] | None = None) -> tuple[set[str], set[str], list[str]]:
    """(dead, started, notes): the labels seen starting nothing, the labels seen starting a job.

    A probe's stall counts only beside a fresh, complete janitor snapshot, whose `label_started` tells a dead size
    from one the org's vCPU cap keeps full (recently_started()). Without one a stall decides nothing and the marks
    keep their state: in run 44296348389 (2026-11-18 11:37Z) the snapshot read returned 403 with the cmux-bot App's
    budget spent, the 4, 8, 16 and 32 vCPU probes waited behind the cap while 2,618 jobs were queued, and all four
    were marked dead, which squeezed every Linux pool onto 2 vCPU. A probe's start always counts."""
    dead: set[str] = set()
    started: set[str] = set()
    # Owned Linux VM labels whose queue waited the stall cutoff: full, whatever they started (below).
    full: set[str] = set()
    stalls: set[str] = set()
    notes: list[str] = []
    if isinstance(health, Mapping):
        checked = parse_time(health.get("checked"))
        labels = health.get("labels")
        if checked is None or not isinstance(labels, Mapping):
            notes.append(f"{HEALTH_VARIABLE} is unreadable; no probe evidence")
        elif not (dt.timedelta(minutes=-1) <= now - checked <= HEALTH_MAX_AGE):
            notes.append(f"{HEALTH_VARIABLE} is from {iso(checked)}, outside the last {HEALTH_MAX_AGE}; no probe evidence")
        else:
            for label, state in labels.items():
                if state == "stalled":
                    stalls.add(str(label))
                elif state == "started":
                    started.add(str(label))
    generated = parse_time(snapshot.get("generated_at")) if isinstance(snapshot, Mapping) else None
    if isinstance(snapshot, Mapping) and generated is None:
        notes.append("the janitor snapshot has no readable generated_at; no snapshot evidence")
    elif generated is not None and not (dt.timedelta(minutes=-1) <= now - generated <= SNAPSHOT_MAX_AGE):
        notes.append(f"the janitor snapshot is from {iso(generated)}, outside the last {SNAPSHOT_MAX_AGE}; "
                     "no snapshot evidence")
    elif generated is not None and pr_runner_pool.snapshot_truncated(snapshot):
        # Its queue counts are partial, so they decide nothing; its starts are still starts. On 2026-11-18 at 14:14Z
        # dropping them sent every Linux pool to the 2 vCPU release valve while 4 and 8 vCPU kept starting jobs.
        started |= recently_started(snapshot, now=now)
        notes.append(f"{pr_runner_pool.snapshot_truncated(snapshot)}; only its recent starts count")
    elif generated is not None:
        dead |= stalls
        stalls = set()
        age = max(0.0, (now - generated).total_seconds() / 60)
        started |= recently_started(snapshot, now=now)
        for label, load in (snapshot.get("pools") or {}).items():
            if not (isinstance(label, str) and (EPHEMERAL.match(label) or TIER_LINUX.fullmatch(label) or owned_lead(label))
                    and isinstance(load, Mapping)):
                continue
            try:
                queued = int(load.get("queued") or 0)
                oldest = float(load.get("oldest_queued_minutes") or 0)
            except (TypeError, ValueError):
                continue
            if owned_lead(label):
                # Our own machines, not a cloud: a job that waited the cutoff there and no idle runner past
                # OWNED_IDLE_HEADROOM means every VM is taken, so the pool overflows to its Blacksmith members until
                # the queue drains, even while the VMs start jobs. Idle runners beside the wait mean the waiting
                # jobs are ones these runners do not take, so the pool stays (owned_idle()). With no idle reading
                # the wait alone decides, as before.
                # The wait is the one the snapshot measured, never that plus the snapshot's age. Adding the age
                # assumes nothing took the job since, which for our pool (hundreds of idle runners, a start in
                # seconds) is a guess that sends every x64 pool to Blacksmith. 2026-11-22 09:37Z: the 09:02Z snapshot
                # read cmux-fleet-linux-x64 1 queued, oldest 0 min, 884 running, a start at 09:03Z; at 35 min old,
                # 0 + 35 crossed the cutoff, the label was marked full, and linux, linux_2, linux_8, linux_16 and
                # linux_32 ran on Blacksmith until 10:25Z. Leo, 2026-11-19, on Blacksmith: "stop ... relying on it".
                if not owned_stalled(label, queued, oldest):
                    continue
                idle = owned_idle(load)
                if idle is not None and idle > OWNED_IDLE_HEADROOM:
                    started.add(label)
                    notes.append(f"{label}: {queued} queued, oldest {oldest:g} min, but {idle} runners idle; "
                                 "not full")
                    continue
                full.add(label)
                continue
            if not simple_pool_picker.blacksmith_stalled(queued, oldest + age):
                continue
            if started_nothing_while_queued(snapshot, label, load, oldest, generated):
                dead.add(label)
            elif isinstance(snapshot.get(LABEL_STARTED_KEY), Mapping):
                # Positive evidence: it runs a job or started one while its oldest job waited, so a
                # dead mark an older rule wrote from the wait alone is cleared now, not at DEAD_TTL.
                started.add(label)
        for label, load in (snapshot.get(NEED_KEY) or {}).items():
            # A need label (NEED_LABEL): dead once a job waited NEED_STALL there with nothing started or running.
            if not (isinstance(label, str) and NEED_LABEL.fullmatch(label) and isinstance(load, Mapping)):
                continue
            try:
                queued = int(load.get("queued") or 0)
                oldest = float(load.get("oldest_queued_minutes") or 0)
            except (TypeError, ValueError):
                continue
            if queued <= 0 or oldest + age < NEED_STALL.total_seconds() / 60:
                continue
            if started_nothing_while_queued(snapshot, label, load, oldest, generated):
                dead.add(label)
                notes.append(f"{label}: {queued} queued, oldest {oldest:g} min, nothing started or running; dead")
            elif isinstance(snapshot.get(LABEL_STARTED_KEY), Mapping):
                started.add(label)
        for entry in snapshot.get("dead_labels") or ():
            if isinstance(entry, Mapping):
                dead |= _labels(entry.get("label"))
                live = entry.get("live")
                if isinstance(live, list):
                    started |= {str(label) for label in live if isinstance(label, str)}
    # An owned lead's queue in CI_FLEET_GATES (gates_queues()), read when it is newer than the snapshot or the snapshot
    # decides nothing: the newer wait replaces the older one. It only marks a lead full; clearing stays with starts and
    # DEAD_TTL, so a rung the pools just left (its queue draining because nothing new goes there) is not sent jobs again.
    as_of, queues = gates_queues(gates, now=now)
    snapshot_fresh = generated is not None and dt.timedelta(minutes=-1) <= now - generated <= SNAPSHOT_MAX_AGE \
        and not pr_runner_pool.snapshot_truncated(snapshot)
    if as_of is not None and (not snapshot_fresh or as_of > generated):
        for label, (queued, oldest) in sorted(queues.items()):
            if owned_stalled(label, queued, oldest):
                if label not in full:
                    notes.append(f"{label}: {queued} queued, oldest {oldest:.1f} min in {FLEET_GATES_VARIABLE} "
                                 f"({iso(as_of)}); full")
                full.add(label)
            elif label in full:
                notes.append(f"{label}: {queued} queued, oldest {oldest:.1f} min in {FLEET_GATES_VARIABLE} "
                             f"({iso(as_of)}), newer than the snapshot; not full")
                full.discard(label)
    # A rung whose started jobs keep ending cancelled (their timeout) is dead however fast it starts them
    # (cut_share_dead()); after the queue rule, so a short wait never clears it.
    for label, why in sorted(cut_share_dead(gates, now=now).items()):
        notes.append(why)
        full.add(label)
    if stalls - started:
        notes.append(f"probe stalled on {', '.join(sorted(stalls - started))} with no fresh janitor snapshot to tell a "
                     "dead size from a full vCPU cap; no new dead mark")
    # A label both started and stalled in one pass (two probes, or a probe and a stale queue) started. A full owned
    # Linux label is dead though it starts jobs: its starts clear the mark only once its queue no longer waits.
    return (dead - started) | full, started - full, notes


def evidence_covers(health: Mapping[str, Any] | None, snapshot: Mapping[str, Any] | None,
                    pools: Mapping[str, Mapping[str, Any]], *, now: dt.datetime,
                    gates: Mapping[str, Any] | None = None) -> set[str]:
    """The labels this pass has fresh evidence about, so a dead mark on one may expire.

    The probe's health (fresh, as label_evidence() reads it) covers the labels it lists. The janitor's
    snapshot (fresh and complete) covers every other pool member: it lists the Blacksmith macOS labels'
    queues, but no Linux label, so the linux pool's sizes are covered only by the probe."""
    covered: set[str] = set()
    # An owned lead (owned_lead()) is never probed: the snapshot covers it, so its full mark can expire.
    probed = {label for label in members(pools["linux"]) if not owned_lead(label)} if "linux" in pools else set()
    if isinstance(health, Mapping):
        checked, labels = parse_time(health.get("checked")), health.get("labels")
        if checked is not None and isinstance(labels, Mapping) and \
                dt.timedelta(minutes=-1) <= now - checked <= HEALTH_MAX_AGE:
            covered |= {str(label) for label in labels}
    generated = parse_time(snapshot.get("generated_at")) if isinstance(snapshot, Mapping) else None
    fresh = generated is not None and dt.timedelta(minutes=-1) <= now - generated <= SNAPSHOT_MAX_AGE
    if fresh and not pr_runner_pool.snapshot_truncated(snapshot):
        covered |= {label for spec in pools.values() for label in members(spec)} - probed
    if fresh:
        # A size the janitor saw start a job recently is covered too, truncated or not: label_evidence() calls it
        # started.
        covered |= recently_started(snapshot, now=now)
    # A fresh CI_FLEET_GATES reading covers the owned leads whose queue it carries (gates_queues()).
    covered |= set(gates_queues(gates, now=now)[1])
    return covered


def recently_started(snapshot: Mapping[str, Any], *, now: dt.datetime) -> set[str]:
    """The Blacksmith labels the janitor's `label_started` shows starting a job within RECENT_START of `now`.

    Such a label is serving, so it is never dead, whatever the probe saw: a probe that waits out its minutes on a
    size that keeps starting jobs is queued behind the org's vCPU cap, not on a dead size."""
    starts = snapshot.get(LABEL_STARTED_KEY)
    if not isinstance(starts, Mapping):
        return set()
    found = set()
    for label, when in starts.items():
        moment = parse_time(when)
        if (isinstance(label, str) and (EPHEMERAL.match(label) or TIER_LINUX.fullmatch(label) or owned_lead(label))
                and moment is not None and dt.timedelta(minutes=-1) <= now - moment <= RECENT_START):
            found.add(label)
    return found


def owned_readings(snapshot: Mapping[str, Any] | None, *, now: dt.datetime
                   ) -> tuple[dict[str, dt.datetime] | None, dict[str, int] | None]:
    """(starts, online) from a fresh janitor snapshot: the newest start on each per-job owned label, and the online
    runners on each persistent label (queue_janitor.attach_owned_idle()). None for a reading the snapshot cannot
    give (stale, undated, an older janitor, an unread roster): no evidence, so nothing is refused on it."""
    generated = parse_time(snapshot.get("generated_at")) if isinstance(snapshot, Mapping) else None
    if generated is None or not (dt.timedelta(minutes=-1) <= now - generated <= SNAPSHOT_MAX_AGE):
        return None, None
    starts: dict[str, dt.datetime] | None = None
    raw = snapshot.get(LABEL_STARTED_KEY)
    if isinstance(raw, Mapping):
        starts = {}
        for label, when in raw.items():
            moment = parse_time(when)
            if per_job(label) and moment is not None and moment <= now + dt.timedelta(minutes=1):
                starts[str(label)] = moment
    online: dict[str, int] | None = None
    for label, load in (snapshot.get("pools") or {}).items():
        count = load.get("online") if isinstance(load, Mapping) else None
        if persistent(label) and isinstance(count, int) and not isinstance(count, bool) and count >= 0:
            online = {**(online or {}), str(label): count}
    # A roster read that listed the owned labels (queue_janitor.attach_owned_idle()) lists a sized owned label only
    # when a runner carries it: a sized label in no entry has none online, so a pool never moves onto it.
    roster = snapshot.get("owned_runners")
    if isinstance(roster, Mapping) and isinstance(roster.get("labels"), Mapping):
        online = {**(online or {})}
        for label, load in roster["labels"].items():
            count = load.get("online") if isinstance(load, Mapping) else None
            if sized_owned(label) and isinstance(count, int) and not isinstance(count, bool) and count >= 0:
                online[str(label)] = count
        online.setdefault(SIZED_ROSTER_READ, 0)
    return starts, online
def slow_waits(snapshot: Mapping[str, Any] | None, *, now: dt.datetime) -> dict[str, float] | None:
    """Blacksmith macOS or x64 Linux label (SLOW_SPILL) -> its oldest queued job's wait in minutes (0 with nothing queued, or not listed), from
    a fresh, complete janitor snapshot; None without one.

    None decides nothing: the slow marks keep their state and no pool spills or comes back (reconcile()). On
    2026-11-28 at 15:47Z the watch's snapshot and run-list reads got 403 (the read budget spent), and a rule judging
    the missing queue as empty would have moved every spilled pool back onto the slow label."""
    generated = parse_time(snapshot.get("generated_at")) if isinstance(snapshot, Mapping) else None
    if generated is None or not (dt.timedelta(minutes=-1) <= now - generated <= SNAPSHOT_MAX_AGE) \
            or pr_runner_pool.snapshot_truncated(snapshot) or not isinstance(snapshot.get("pools"), Mapping):
        return None
    waits: dict[str, float] = {}
    for label, load in snapshot["pools"].items():
        if not (isinstance(label, str) and SLOW_SPILL.match(label) and isinstance(load, Mapping)):
            continue
        try:
            queued = int(load.get("queued") or 0)
            oldest = float(load.get("oldest_queued_minutes") or 0)
        except (TypeError, ValueError):
            return None
        waits[label] = oldest if queued > 0 else 0.0
    return waits


def unproven(label: str, served: Mapping[str, Any]) -> bool:
    """An owned Mac fleet Linux VM label (OWNED_EPHEMERAL_LINUX) no runner has been seen taking a job on.

    Its runners are scale-set clones that register only when a job is handed to them, so an idle label lists no
    runner, and a label whose scale sets never came up lists none either. Only a start tells them apart. The stall
    rule (label_evidence()) needs a job queued there, so a pool nothing reads yet was never judged: at about 07:26Z on
    2026-11-22 the writer put linux_owned_small back on glaeda-linux-arm64, which no runner had ever served, and the
    coordinator's FIRE read "No runner registered for manaflow-ai/cmux carries that label, so every job routed through
    it sits queued". Until a start is seen (a job pinned to the label, whose start the janitor's `label_started`
    records) the pool takes its Blacksmith members. The owned GCP label is not judged this way: its runners stand
    registered and its pools' readers queue there, so the stall rule marks it within the cutoff."""
    return owned_ephemeral(label) and label not in served


def proof_problem(label: str, *, last: Mapping[str, str], waits: Mapping[str, str], now: dt.datetime) -> str | None:
    """Why per-job `label` has not shown it can take a job, "capped" once its wait reached PROOF_WAIT_CAP, else None.

    Its proof is a start later than both PER_JOB_PROOF ago and its wait's time (an expired full mark: a full label
    still starts jobs, so only a start after the mark shows room)."""
    seen = parse_time(last.get(label))
    since = parse_time(waits.get(label))
    after = now - PER_JOB_PROOF if since is None else max(now - PER_JOB_PROOF, since)
    if seen is not None and seen > after:
        return None
    if since is not None and now - since >= PROOF_WAIT_CAP:
        return "capped"
    return f"has started nothing since {iso(after)}"


def reconcile(current: Mapping[str, Any], pools: Mapping[str, Mapping[str, Any]], *,
              dead_now: Iterable[str], served_now: Iterable[str], now: dt.datetime,
              covered: Iterable[str] | None = None, starts_now: Mapping[str, dt.datetime] | None = None,
              online: Mapping[str, int] | None = None,
              waits: Mapping[str, float] | None = None) -> tuple[dict[str, Any], list[str]]:
    """The next RUNNER_POOLS value and a line per change. `current` is parse_value()'s output.

    `covered` (evidence_covers()) names the labels whose marks may expire; None lets every mark expire.
    `starts_now` and `online` are owned_readings(): with them a pool's label must show proof of its kind
    (PER_JOB_PROOF); None for either is no evidence of that kind: nothing is refused on it, and no pool moves onto a persistent label without an online count (LiveOnly). `waits`
    (slow_waits()) moves the slow marks; None keeps them and every pool's spill as they are."""
    lines: list[str] = []
    marks: dict[str, str] = {}
    expired: dict[str, str] = {}
    known_now = None if covered is None else set(covered)
    for label, since in (current.get(DEAD_KEY) or {}).items():
        seen = parse_time(since)
        if seen is not None and now - seen < DEAD_TTL:
            marks[label] = since
        elif seen is not None and known_now is not None and label not in known_now \
                and not NEED_LABEL.fullmatch(label):
            # A need label's mark is judged again each pass (label_evidence()), so it expires at DEAD_TTL.
            # No fresh evidence about this label: it stays dead rather than taking jobs again on a guess.
            marks[label] = since
            lines.append(f"{label}: dead mark past {DEAD_TTL} kept; no fresh evidence about it this pass")
        else:
            lines.append(f"{label}: dead mark expired; it may take jobs again")
            if seen is not None:
                expired[label] = since
    for label in sorted(set(served_now)):
        if marks.pop(label, None):
            lines.append(f"{label}: started a job; it takes jobs again")
    for label in sorted(set(dead_now)):
        if label not in marks:
            lines.append(f"{label}: dead (no job started there while one waited)")
        marks[label] = iso(now)
    known = {label for spec in pools.values() for label in members(spec)}
    marks = {label: since for label, since in marks.items() if label in known or NEED_LABEL.fullmatch(label)}
    served = {label: since for label, since in (current.get(SERVED_KEY) or {}).items() if label in known}
    for label in sorted(set(served_now)):
        if owned_ephemeral(label) and label in known and label not in served:
            served[label] = iso(now)
            lines.append(f"{label}: an owned Linux VM runner took a job; the pools may lead with it")
    last = {label: since for label, since in (current.get(LAST_START_KEY) or {}).items()
            if label in known and per_job(label)}
    fresh_starts = dict(starts_now or {})
    if starts_now is None:
        # No snapshot reading: a start the probe evidence saw (served_now) is dated now.
        fresh_starts = {label: now for label in served_now}
    for label, moment in fresh_starts.items():
        before = parse_time(last.get(label))
        if label in known and per_job(label) and (before is None or moment > before):
            last[label] = iso(moment)
    proof_waits = {label: since for label, since in (current.get(PROOF_WAIT_KEY) or {}).items()
             if label in known and per_job(label) and label not in marks}
    if starts_now is not None:
        for label, since in expired.items():
            if per_job(label) and label in known:
                proof_waits[label] = since
    roster_read = online is not None and SIZED_ROSTER_READ in online
    offline = {label for label in known if persistent(label) and online is not None
               and online.get(label, 0 if roster_read and sized_owned(label) else None) == 0
               and label not in served_now}
    skipped = set(marks) | offline | {label for label in known if unproven(label, served)}
    # Leo, 2026-12-17: "jobs only to labels with live runners". A persistent label with no runner count this
    # pass (no fresh snapshot, or its roster did not list it) is not proven live: a pool never moves onto it
    # (the 2026-12-17 incident put linux* on cmux-fleet-linux-x64 with 0 online). A pool already on it stays.
    unverified = {label for label in known if persistent(label) and label not in offline
                  and label not in served_now and (online is None or label not in online)}
    slow = {label: since for label, since in (current.get(SLOW_KEY) or {}).items()
            if label in known and SLOW_SPILL.match(label)}
    if waits is None:
        if slow:
            lines.append(f"slow marks kept ({', '.join(sorted(slow))}); no fresh, complete janitor snapshot this pass")
    else:
        for label in sorted(label for label in known if SLOW_SPILL.match(label)):
            wait = float(waits.get(label, 0.0))
            limit = slow_spill_minutes(label)
            if wait >= limit and label not in slow:
                slow[label] = iso(now)
                lines.append(f"{label}: slow (oldest queued {wait:g} min, at least {limit:g})")
            elif wait < limit / 2 and label in slow:
                del slow[label]
                lines.append(f"{label}: queue cleared (oldest queued {wait:g} min); it takes its pools back")
    in_use = {current.get(name) for name in pools}
    tried: set[str] = set()

    def needs_proof(name: str, label: str) -> bool:
        """Whether moving pools.<name> onto per-job `label` waits for a start (proof_problem())."""
        if starts_now is None or not per_job(label) or current.get(name) == label or label in in_use:
            return False
        problem = proof_problem(label, last=last, waits=proof_waits, now=now)
        if problem is None:
            proof_waits.pop(label, None)
            return False
        if problem == "capped":
            if label not in tried:
                lines.append(f"{label}: no start seen since {proof_waits[label]}, {PROOF_WAIT_CAP} ago; trying it again")
                tried.add(label)
            return False
        proof_waits.setdefault(label, iso(now))
        lines.append(f"pools.{name}: {label} (runners register per job) {problem}; passed over")
        return True

    value: dict[str, Any] = {}
    for name, spec in sorted(pools.items()):
        candidates = members(spec)
        for label in candidates:
            if label in offline and current.get(name) == label:
                lines.append(f"pools.{name}: {label} has no runner online; passed over")
        for label in candidates:
            if label in unverified and label not in skipped and current.get(name) not in (None, label):
                lines.append(f"pools.{name}: {label} has no runner count this pass (no fresh janitor snapshot, or its "
                             "roster did not list it); not moved onto")
        chosen = next((label for label in candidates if label not in skipped and not needs_proof(name, label)
                       and not (label in unverified and current.get(name) not in (None, label))), None)
        if candidates and unproven(candidates[0], served) and current.get(name) == candidates[0]:
            lines.append(f"pools.{name}: no runner has ever taken a job on {candidates[0]}; passed over")
        if chosen is None:
            # Every member is dead: the first member, never a size outside the declared members (allowed()).
            kept = current.get(name) if current.get(name) in candidates else None
            # Never switch onto a dead label: keep the current member; with none, the declared first member.
            chosen = kept or candidates[0]
            if current.get(name) != chosen:
                lines.append(f"pools.{name}: every member is dead ({', '.join(candidates)}); keeping {chosen}")
        if chosen in slow:
            spill, why = spill_target(candidates, chosen, skipped, current.get(name), waits)
            if spill is not None:
                chosen = spill
            if why:
                lines.append(f"pools.{name}: {why}")
        if current.get(name) != chosen:
            lines.append(f"pools.{name}: {current.get(name) or 'unset'} -> {chosen}")
        value[name] = chosen
    value[DEAD_KEY] = dict(sorted(marks.items()))
    if served:
        value[SERVED_KEY] = dict(sorted(served.items()))
    for label in tried:
        proof_waits.pop(label, None)
    if starts_now is not None:
        proof_waits = {label: since for label, since in proof_waits.items()
                       if proof_problem(label, last=last, waits=proof_waits, now=now) is not None}
    if last:
        value[LAST_START_KEY] = dict(sorted(last.items()))
    if proof_waits:
        value[PROOF_WAIT_KEY] = dict(sorted(proof_waits.items()))
    if slow:
        value[SLOW_KEY] = dict(sorted(slow.items()))
    comparable = {key: current.get(key) for key in value}
    if comparable != value or UPDATED_KEY not in current or (SLOW_KEY in current) != (SLOW_KEY in value):
        value[UPDATED_KEY] = iso(now)
    else:
        value[UPDATED_KEY] = current[UPDATED_KEY]
    return value, lines


def spill_target(candidates: Sequence[str], slow_label: str, passed: set[str], current: str | None,
                 waits: Mapping[str, float] | None) -> tuple[str | None, str]:
    """The member a pool leaves its slow `slow_label` for, or None to stay, and why.

    Only the next member not passed over (dead or unproven) takes it, and only with headroom (a slow one has none): its oldest wait
    under half of SLOW_SPILL_MINUTES to move there, under all of it to stay there. Without a fresh reading (`waits`
    None) a pool already spilled stays and one not spilled does not move."""
    later = candidates[candidates.index(slow_label) + 1:]
    if SLOW_SPILL_LINUX.match(slow_label):
        # Each sponsor's Linux sizes share its own vCPU cap; shed only across sponsors (Blacksmith <-> Namespace).
        if namespace(slow_label):
            later = [label for label in later if X64_SIZE.match(label)]
        else:
            later = [label for label in later if namespace(label)]
    target = next((label for label in later if label not in passed), None)
    if target is None:
        return None, f"{slow_label} is slow and no later member is free to take its jobs" if later else ""
    if waits is None:
        return (target, "") if current == target else (None, "")
    wait = float(waits.get(target, 0.0))
    limit = slow_spill_minutes(slow_label)
    bound = limit if current == target else limit / 2
    if wait < bound:
        return target, f"{slow_label} is slow; spilling to {target} (oldest queued {wait:g} min, under {bound:g})"
    return None, (f"{slow_label} is slow but {target} has no headroom (oldest queued {wait:g} min, at least "
                  f"{bound:g}); staying")


def render(value: Mapping[str, Any]) -> str:
    out = {key: label.split(WORD_JOIN) if not str(key).startswith("_") and composite(label) else label
           for key, label in value.items()}
    return json.dumps(out, sort_keys=True, separators=(",", ":"))


def _health(switch: Any, env: Mapping[str, str]) -> Mapping[str, Any] | None:
    """The probe's per-label health: live through the API when a client can read it, else the job's env."""
    raw = None
    if switch is not None and hasattr(switch, "get_variable"):
        try:
            raw = switch.get_variable(HEALTH_VARIABLE)
        except Exception as error:  # noqa: BLE001 - missing health only means no probe evidence
            print(f"::warning title=Runner pools::could not read {HEALTH_VARIABLE} ({error}); using the job's value")
    if raw is None:
        raw = env.get(HEALTH_VARIABLE)
    try:
        value = json.loads(raw) if (raw or "").strip() else None
    except ValueError:
        value = None
    return value if isinstance(value, Mapping) else None


class Variables:
    """Read and write repository variables with the switch's token (cloud_overflow_switch.GitHub)."""

    def __init__(self, token: str, repo: str) -> None:
        import cloud_overflow_switch  # noqa: PLC0415 - its client already writes variables
        self.client = cloud_overflow_switch.GitHub(token, repo)

    def get_variable(self, name: str) -> str | None:
        try:
            return str(self.client.request("GET", f"/actions/variables/{name}").get("value"))
        except RuntimeError as error:
            if getattr(error, "status", None) == 404:
                return None
            raise

    def set_variable(self, name: str, value: str) -> None:
        self.client.set_variable(name, value)


# The watch job (ci-cloud-overflow-probe.yml) runs a full pass every 10 minutes. Between passes --fast-watch reads
# CI_FLEET_GATES every FAST_WATCH_EVERY seconds and runs a pass as soon as it shows an owned lead past its cutoff that
# RUNNER_POOLS has not marked (gates_due()), until FAST_WATCH_MARGIN before the next scheduled run and at most
# FAST_WATCH_MAX: the next run waits on the watch's concurrency group, so the watch never runs past its own slot.
# One variable read a tick; a pass (its janitor snapshot, health and run sample reads) only when the verdict changed.
FAST_WATCH_EVERY = 30
FAST_WATCH_MAX = dt.timedelta(minutes=9)
FAST_WATCH_MARGIN = dt.timedelta(seconds=20)
FAST_WATCH_SLOT = dt.timedelta(minutes=10)


def dead_marks(raw: str | None) -> set[str]:
    """The labels a RUNNER_POOLS value's `_dead` names; an unreadable value names none."""
    try:
        value = json.loads(raw) if (raw or "").strip() else {}
    except ValueError:
        return set()
    dead = value.get(DEAD_KEY) if isinstance(value, Mapping) else None
    return {str(label) for label in dead} if isinstance(dead, Mapping) else set()


def gates_due(gates: Mapping[str, Any] | None, pools_raw: str | None, *, now: dt.datetime) -> list[str]:
    """The owned leads a fresh CI_FLEET_GATES reading shows past their cutoff (owned_stalled()) that RUNNER_POOLS
    does not mark yet: a full pass now moves their pools off them."""
    _, queues = gates_queues(gates, now=now)
    marked = dead_marks(pools_raw)
    return sorted(label for label, (queued, oldest) in queues.items()
                  if owned_stalled(label, queued, oldest) and label not in marked)


def fast_watch_deadline(start: dt.datetime) -> dt.datetime:
    """FAST_WATCH_MARGIN before the next FAST_WATCH_SLOT boundary (the schedule's next run), at most FAST_WATCH_MAX."""
    slot = FAST_WATCH_SLOT.total_seconds()
    boundary = dt.datetime.fromtimestamp((start.timestamp() // slot + 1) * slot, UTC)
    return min(boundary - FAST_WATCH_MARGIN, start + FAST_WATCH_MAX)


def run_full_pass(env: Mapping[str, str], pools_raw: str | None) -> int:
    """One full pass as the watch's pools step runs it: this policy alone, planning from the live RUNNER_POOLS (the
    job-start value predates this job's own writes). No pinned spill runs beside it (cmux#75635 deleted the pickers;
    RFD 0106)."""
    import subprocess  # noqa: PLC0415 - only the fast watch starts passes
    child = {**env, VARIABLE: pools_raw or env.get(VARIABLE) or ""}
    return subprocess.run([sys.executable, str(Path(__file__).resolve())], env=child, check=False).returncode


def fast_watch(env: Mapping[str, str], switch: Any, *, clock: Any = None, sleep: Any = None, run_pass: Any = None,
               every: float = FAST_WATCH_EVERY, deadline: dt.datetime | None = None) -> int:
    """Re-judge the owned leads from CI_FLEET_GATES every `every` seconds until `deadline`; a pass when gates_due().
    A label one pass already ran for is not run for again this watch: a pass that did not mark it would not on the
    next tick either, and each costs about 54 API reads."""
    import time  # noqa: PLC0415
    clock = clock or (lambda: dt.datetime.now(UTC))
    sleep = sleep or time.sleep
    run_pass = run_pass or run_full_pass
    if switch is None or not hasattr(switch, "get_variable"):
        print(f"::warning title=Runner pools::no switch token to read {FLEET_GATES_VARIABLE} live; no fast watch")
        return 0
    deadline = deadline or fast_watch_deadline(clock())

    def live_pools() -> str | None:
        try:
            return switch.get_variable(VARIABLE)
        except Exception as error:  # noqa: BLE001 - unread: the next tick reads again
            print(f"::warning title=Runner pools::could not read {VARIABLE} ({error})")
            return None

    pools_raw = live_pools()
    tried: set[str] = set()
    ticks = passes = 0
    while clock() + dt.timedelta(seconds=every) <= deadline:
        sleep(every)
        ticks += 1
        now = clock()
        try:
            raw = switch.get_variable(FLEET_GATES_VARIABLE)
            gates = json.loads(raw) if (raw or "").strip() else None
        except Exception as error:  # noqa: BLE001 - one missed reading; the next tick reads again
            print(f"{iso(now)} could not read {FLEET_GATES_VARIABLE} ({error})")
            continue
        if pools_raw is None:
            pools_raw = live_pools()
            if pools_raw is None:
                continue
        due = [label for label in gates_due(gates if isinstance(gates, Mapping) else None, pools_raw, now=now)
               if label not in tried]
        if not due:
            continue
        print(f"{iso(now)} {FLEET_GATES_VARIABLE} shows {', '.join(due)} past its cutoff, unmarked in {VARIABLE}; "
              "running a pass")
        tried |= set(due)
        passes += 1
        code = run_pass(env, pools_raw)
        if code != 0:
            print(f"::warning title=Runner pools::the fast watch's pass exited {code}")
        pools_raw = live_pools()
    print(f"fast watch: {ticks} ticks, {passes} passes, until {iso(deadline)}")
    return 0


def main(argv: Sequence[str] | None = None, env: Mapping[str, str] | None = None, *,
         api: Any = None, switch: Any = None, now: dt.datetime | None = None, fallback: Any = None) -> int:
    env = os.environ if env is None else env
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check", action="store_true", help="validate the live RUNNER_POOLS and exit")
    parser.add_argument("--dry-run", action="store_true",
                        default=(env.get("DRY_RUN", "").strip().lower() in {"1", "true", "yes"}))
    parser.add_argument("--fast-watch", action="store_true",
                        help=f"re-judge the owned leads from {FLEET_GATES_VARIABLE} every {FAST_WATCH_EVERY} s until "
                             "the next scheduled pass, running a pass when one is due (fast_watch())")
    args = parser.parse_args(argv)
    if args.fast_watch:
        repo = env.get("GH_REPO") or env.get("GITHUB_REPOSITORY") or ""
        if switch is None and (env.get("SWITCH_TOKEN") or "").strip() and repo:
            switch = Variables(str(env["SWITCH_TOKEN"]).strip(), repo)
        return fast_watch(env, switch)
    now = now or dt.datetime.now(UTC)
    pools = load_pools(env=env)
    stale_override = (env.get(HOSTED_OVERRIDE) or "").strip()
    if stale_override:
        print(f"::error title=Runner pools::{HOSTED_OVERRIDE}={stale_override!r} is set, and no pool runs on GitHub-hosted "
              "runners (Leo, 2026-11-19: \"F*** GitHub.\"); it is ignored. Delete it: gh variable delete "
              f"{HOSTED_OVERRIDE} -R manaflow-ai/cmux")
    problems = spec_problems(pools)
    if problems:
        for problem in problems:
            print(f"::error title=Runner pools::{problem}")
        return 1
    current, dropped = parse_value(env.get(VARIABLE), pools)
    if args.check:
        mirrored = {name: env.get(name) for name in MIRRORS}
        found = dropped + value_problems(current, pools) + mirror_problems(
            mirrored, pools, record=env.get(OVERFLOW_RECORD))
        for problem in found:
            print(f"::error title=Runner pools::{problem}")
        return 1 if found or stale_override else 0
    for note in dropped:
        print(f"::warning title=Runner pools::{note}")

    repo = env.get("GH_REPO") or env.get("GITHUB_REPOSITORY") or ""
    if switch is None and (env.get("SWITCH_TOKEN") or "").strip() and repo:
        switch = Variables(str(env["SWITCH_TOKEN"]).strip(), repo)
    if api is None and env.get("GH_TOKEN") and repo:
        api = pr_runner_pool.GitHub(str(env["GH_TOKEN"]), repo)
    snapshot = None
    if api is not None:
        try:
            snapshot = api.snapshot(now=now)
        except Exception as error:  # noqa: BLE001 - a missing snapshot only means no janitor evidence
            fallback_token = (env.get("GH_FALLBACK_TOKEN") or "").strip()
            if fallback is None and fallback_token and fallback_token != (env.get("GH_TOKEN") or "").strip() \
                    and repo:
                fallback = pr_runner_pool.GitHub(fallback_token, repo)
            if fallback is None:
                print(f"::warning title=Runner pools::no janitor snapshot ({error}); judging on the probe alone")
            else:
                # The cmux-bot read budget is org-wide and runs out: on 2026-11-18 from 11:18Z every read was
                # refused (403), every probe but 2 vCPU waited out its minutes under the vCPU cap, and with no
                # snapshot every Linux pool went to the 2 vCPU release valve. Ask once more with the workflow
                # token (a run read, which that token can do; it can never read a variable).
                try:
                    snapshot = fallback.snapshot(now=now)
                    if snapshot is None:
                        print(f"::warning title=Runner pools::no janitor snapshot ({error}; fallback: no trusted "
                              "snapshot); judging on the probe alone")
                    else:
                        print(f"::notice title=Runner pools::janitor snapshot read with the fallback token ({error})")
                except Exception as second:  # noqa: BLE001 - as above
                    print(f"::warning title=Runner pools::no janitor snapshot ({error}; fallback: {second}); "
                          "judging on the probe alone")
    health = _health(switch, env)
    gates = _gates(switch, env)
    dead, started, notes = label_evidence(health, snapshot, now=now, gates=gates)
    for note in notes:
        print(note)
    starts_now, online = owned_readings(snapshot, now=now)
    value, lines = reconcile(current, pools, dead_now=dead, served_now=started, now=now,
                             covered=evidence_covers(health, snapshot, pools, now=now, gates=gates),
                             starts_now=starts_now, online=online, waits=slow_waits(snapshot, now=now))
    # The mirrored and raw-label variables and the switch's record, read live: the switch step just before this
    # one may have moved them, so the job-start values could undo its failover.
    live, record, readable = _live(switch, env)
    owned = switch_owned(record) if readable else None
    previous_homes = current.get(RAW_HOME_KEY) or {}
    if owned is not None:
        homes, said = raw_homes(previous_homes, live, value[DEAD_KEY], pools, owned=owned)
        lines += said
    else:
        homes = dict(previous_homes)
    if homes:
        value[RAW_HOME_KEY] = homes
    if homes != previous_homes:
        value[UPDATED_KEY] = iso(now)
    for line in lines:
        print(line)
    summary = env.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write("### Runner pools\n\n" + ("\n".join(f"- {line}" for line in lines) or "- no change")
                         + "\n\n```json\n" + json.dumps(value, indent=2, sort_keys=True) + "\n```\n")
    writes: list[tuple[str, str]] = []
    if render(value) == (env.get(VARIABLE) or "").strip():
        print(f"{VARIABLE} unchanged")
    else:
        writes.append((VARIABLE, render(value)))
    if readable:
        writes += mirror_writes(value, live, record=record, pools=pools)
    if owned is not None:
        # Every raw-label move is a warning, so the run's annotations say which variables left which label.
        for name, target, was, why in raw_writes(value, live, owned=owned):
            print(f"::warning title=Runner pools::{name}: {was or 'unset'} -> {target} ({why}; "
                  f"{VARIABLE}.{RAW_HOME_KEY} keeps its home)")
        moved = nightly_slot_move(live, gates, now=now, owned=owned)
        if moved:
            name, target, was, why = moved
            print(f"::warning title=Runner pools::{name}: {was} -> {target} ({why})")
            writes.append((name, target))
    if not writes:
        return 0
    if args.dry_run:
        for name, raw in writes:
            print(f"{name} would be {raw} (dry run)")
        return 0
    if switch is None:
        for name, raw in writes:
            print(f"::error title=Runner pools::no switch token (GLAEDA_ROUTE_APP_ID); {name} stays "
                  f"{env.get(name) or 'unset'}; it should be {raw}")
        return 1
    for name, raw in writes:
        switch.set_variable(name, raw)
        print(f"{name} = {raw}")
    return 0


def _live(switch: Any, env: Mapping[str, str]) -> tuple[dict[str, str | None], str | None, bool]:
    """(MIRRORS values, the overflow record, whether they were read) through the API, else the job's env.

    The RAW_LABEL_VARS values this pass could read are in the same map; one it could not read is absent, so it is
    never moved on a guess (raw_homes(), raw_writes())."""
    names = (*MIRRORS, OVERFLOW_RECORD)
    if switch is not None and hasattr(switch, "get_variable"):
        try:
            got = {name: switch.get_variable(name) for name in names}
        except Exception as error:  # noqa: BLE001 - an unread variable is never overwritten on a guess
            print(f"::warning title=Runner pools::could not read {', '.join(names)} ({error}); not moving them")
            return {}, None, False
    else:
        # A step that does not hand them in has not read them: unset is not the same as unknown.
        if any(name not in env for name in names):
            return {}, None, False
        got = {name: env.get(name) for name in names}
    record = got.pop(OVERFLOW_RECORD)
    for name in RAW_LABEL_VARS:
        if switch is not None and hasattr(switch, "get_variable"):
            try:
                got[name] = switch.get_variable(name)
            except Exception as error:  # noqa: BLE001 - an unread variable is never moved
                print(f"::warning title=Runner pools::could not read {name} ({error}); not moving it")
        elif name in env:
            got[name] = env.get(name)
    return got, record, True


if __name__ == "__main__":
    sys.exit(main())
