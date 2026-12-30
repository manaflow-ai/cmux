#!/usr/bin/env python3
"""Pick the signer Mac for one nightly-next-one build, so two builds can run at once, one per signer Mac.

Why: docs/ci/nightly-workflow-notes.md#note-33 (design manaflow-ai/cmuxterm-hq#17011, 2026-11-21). Both signer Macs
(signer A and signer B) carry the signer label glaeda-trusted-next-signing, and each has more than one runner with it.
With the label alone, GitHub can hand two in-flight builds to signer A's two runners: the second then waits in
glaeda's start hook for the whole Mac while signer B sits idle. So nightly.yml's pick-nightly-next-signer runs this
script, and nightly-next-one takes:

- runs-on: the pin printed here, `["mac-trusted-signing","glaeda-runner-<runner>"]`. It ALWAYS starts with
  the literal signer label, so it can only narrow within the signers, never widen past them (the pattern
  signing_runner.drained_runner(..., signer_only=True) prints for the split signing jobs).
- concurrency: `nightly-next-one-push-<host>` for a push or the loop's retry (one build per Mac, never cancelled),
  host in HOSTS.

The pick, in order:
1. A free signer: a host in HOSTS with an online, idle signer runner, no busy signer runner and no open loop run's
   nightly-next-one queued, pending or running for it. A wholly idle one first (no other runner of that Mac busy:
   the build waits for the Mac's other jobs; WHOLLY_IDLE_FIRST), then a recent fast prebuilt handoff,
   then a recent successful Release build and HOSTS order (SIGNER_ORDER). Both use the jobs read for health.
   A host whose newest finished nightly-next-one failed goes after every healthy host, here and in step 2
   (failed_last; read from the open loop runs and the newest RECENT_DONE finished ones, advisory: a failed read
   keeps the pick).
2. Else the host whose holder ends soonest: a host busy only with a signer tail job (keep-published-dsyms,
   the delta jobs; minutes), then a holder at or past FINISH_STEPS (notarizing or publishing), then the holder
   that started first. A tail in LONG_TAIL_JOBS (sign-live-code-variant: a whole-Mac signing job of 20 to 70 min)
   is no short tail: it ranks with the builds, by its start (LONG_TAIL_IS_A_BUILD). Ties go to HOSTS order
   (SIGNER_ORDER), never to the host name. A host that already has a nightly-next-one waiting for it is never picked: a second waiting
   job in its group would get GitHub to replace (cancel) the first.
Before 1 and 2, a pick that started before this one in another open loop run and whose nightly-next-one does not
exist yet (pending_picks: its pick-nightly-next-signer job running or done, its build job not created) takes its
host first, as a waiting claim: the same pick, made for it, in order of its start (then job id). Why: 2026-11-29 the
picks of runs 46240410133 and 46240936075 ran 6 s apart (verdicts 08:09:40Z and 08:09:46Z), neither saw the other,
both took signer A "an idle signer with no nightly-next-one for it", and the second waited 32 min in
signer A's nightly-next-one-push-<host> group (08:09:52Z to 08:42:12Z) while signer B was wholly free. The earlier pick wins, so two
concurrent picks compute the same split. A pick that started after this one is not counted (it counts this one),
and a failed read of this run's own jobs keeps the pick without pending picks (advisory, like failed_last).
3. Else, and on ANY failure (no usable runner state, a read that fails, a malformed answer): host FALLBACK_HOST (the first of HOSTS)
   and the pin of the label alone, which is exactly the routing before this script (one group, either Mac).

Reads start with vars.CI_RUNNER_STATE (the runner census runner-heal publishes every two minutes, no API call).
Run and job listings retry a timeout once on the last token. A finished pick's log uses gh_http, which can retry
a transient failure or wait for a rate limit within a READ_TIMEOUT budget. An unreadable log keeps the replay. The
reads go first as SPARE_READ_TOKEN (the glaeda-route App's read-only token decide already mints: its own hourly
budget) and, on a 403 or 429 or with no spare, as the job's GITHUB_TOKEN (actions: read). With the GITHUB_TOKEN alone
the shared budget ran dry and the pick fell back (run 45575194160, 2026-11-25: "HTTP Error 403: Forbidden"), so
both builds took one signer and the second waited 10.5 min at the slot. Leo (ask-c0123d25e8): "why so long that they
didnt publish either tho cuz it's been 5h". The script never fails the job.

The hedge (nightly.yml's nightly-next-hedge): the OTHER signer Mac compiles the same tree, no signing, no publish,
so a build that breaks on one Mac and not the other shows as a disagreement (the flake signal), not just a red
nightly. Leo (ask-bedbdb1917): "YOU CANNOT HAVE A SINGLE LANE THAT IS UNRELIABLE FOR NIGHTLIES. YOU CANNOT. YOU
MUST HAVE MORE." hedge() names that Mac only when it is wholly free: an online idle signer runner, no busy runner
of that host (a tail job: pkg, dSYMs, deltas) and no nightly-next-one holding or waiting for it. Else no hedge
(hedge_pin empty, with the reason): the hedge never takes a Mac from a tail job or a build. The fallback pick (the
label alone) has no hedge either, since its host is not known.

usage: nightly_next_signer_pick.py   (env: GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_TOKEN, CI_RUNNER_STATE)
Writes host=..., pin=..., reason=..., hedge_host=..., hedge_pin=... and hedge_reason=... to $GITHUB_OUTPUT.
"""
from __future__ import annotations

import concurrent.futures
import datetime as dt
import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable, Collection, Mapping, Sequence

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
import gh_http  # noqa: E402
import glaeda_log  # noqa: E402
import pr_runner_pool as pool  # noqa: E402
import signing_runner  # noqa: E402
from signing_runner import SIGNER_LABEL, member  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=8)

# Nightly runs the workflow commit's sparse checkout. Older signing_runner copies
# expose only the single trusted signer label, which remains their entire allowlist.
SIGNER_LABELS = getattr(signing_runner, "SIGNER_LABELS", (SIGNER_LABEL,))

# The signer Macs are every host whose glaeda runner carries SIGNER_LABEL in the runner census (signer_hosts), each
# its own slot (concurrency group nightly-next-one-push-<host>). HOSTS is only the preference order among them: a
# third Mac glaeda gives the signer label is picked with no cmux change (Leo, 2026-11-29: "and why is there a
# <host>-glaeda called as such anyways"; one named Mac signed or hedged every nightly). A host name is checked
# against HOST_NAME before it names a group. The order is configuration, not code: the repository variable
# NIGHTLY_NEXT_SIGNER_ORDER (below) names the hosts, so this public copy names no fleet host. Unset, the census's signer
# hosts are taken by name (signers).
HOST_NAME = re.compile(r"^[a-z0-9][a-z0-9._-]{0,62}$")
# SIGNER_ORDER (2026-12-05): the repository variable NIGHTLY_NEXT_SIGNER_ORDER (comma-separated hosts) sets the
# preference order among free signers, so the Mac whose Release build is fastest goes first; the per-host build times
# that set it are measured outside this repository. Its hosts go first, then the rest of HOSTS; unset or malformed
# (a name HOST_NAME refuses), HOSTS as written.
DEFAULT_HOSTS: tuple[str, ...] = ()


def host_order(raw: str | None) -> tuple[str, ...]:
    names = [name.strip() for name in (raw or "").split(",") if name.strip()]
    if not names or not all(HOST_NAME.fullmatch(name) for name in names):
        return DEFAULT_HOSTS
    return tuple(dict.fromkeys([*names, *DEFAULT_HOSTS]))


HOSTS = host_order(os.environ.get("NIGHTLY_NEXT_SIGNER_ORDER"))
# NIGHTLY_NEXT_SIGNER_EXCLUDE (comma-separated hosts): hosts that never sign or hedge. The fleet's reserved hosts
# (machines/fleet/reservations.json) are published here through the same repository-variable path as
# NIGHTLY_NEXT_SIGNER_ORDER; a reserved Mac's runner may still carry the signer label, and a build pinned to it waits
# for a host we may not use (run 47693082357: the hedge queued 25+ min on a reserved Mac's runner). Malformed names are dropped.
def host_set(raw: str | None) -> frozenset[str]:
    return frozenset(n for n in (s.strip() for s in (raw or "").split(",")) if HOST_NAME.fullmatch(n))


EXCLUDED = host_set(os.environ.get("NIGHTLY_NEXT_SIGNER_EXCLUDE"))
# NIGHTLY_NEXT_SIGNER_LOAD (Leo, 2026-12-07, asking that the pick avoid a host whose load is over its core
# count): JSON {"generated_at": ISO-8601, "hosts": {"<host>": {"load1": float, "cores": int}}}. A signer whose
# 1-minute load is over its cores comes after every other one, at each step of the pick, the same way a host whose last
# build failed does (an overloaded signer took 2-3x as long to build on 2026-12-07, at load ~105 on 30 cores). A
# reading older than LOAD_MAX_AGE_SECONDS, or a malformed one, demotes nothing.
LOAD_MAX_AGE_SECONDS = 30 * 60


# Each host's reading may also carry "free_gb" (decimal GB free on the build volume, from NOW's host_disk), and may
# carry only some of the fields: a field a host's reading lacks, or cannot parse, demotes that host for nothing.
# DISK_FLOOR_GB: a signer with less free disk than this comes after every other one, like an overloaded one.
# Evidence (2026-12-07): run 47935585158's nightly-next-one started on a signer with 18.2 GB free and died 14 min
# later with "No space left on device" while "Build nightly app (Release)" was still compiling, before link, archive
# and DMG. So a Release nightly build's peak scratch is over 18 GB, more with the signer's other jobs beside it; the
# retry (run 47938657836) built on a signer with ~145 GB free and passed. 40 GB is about twice that lower bound, and
# above the 30 GiB free-space floor the fleet's disk report holds the signer Macs to, so a host about to be cleaned
# is not handed a build.
DISK_FLOOR_GB = 40.0


def _readings(raw: str | None, now: dt.datetime | None) -> dict[str, Mapping[str, Any]]:
    """The fresh NIGHTLY_NEXT_SIGNER_LOAD document's host readings; {} when stale, missing or malformed."""
    try:
        document = json.loads(raw or "")
        generated = dt.datetime.fromisoformat(str(document["generated_at"]).replace("Z", "+00:00"))
        now = now or dt.datetime.now(dt.timezone.utc)
        if not 0 <= (now - generated).total_seconds() <= LOAD_MAX_AGE_SECONDS:
            return {}
        return {str(host): reading for host, reading in dict(document["hosts"]).items()
                if HOST_NAME.fullmatch(str(host)) and isinstance(reading, Mapping)}
    except Exception:  # noqa: BLE001 - no reading demotes nothing
        return {}


def _flagged(raw: str | None, now: dt.datetime | None, test: Callable[[Mapping[str, Any]], bool]) -> frozenset[str]:
    out = set()
    for host, reading in _readings(raw, now).items():
        try:
            if test(reading):
                out.add(host)
        except Exception:  # noqa: BLE001 - a field this host's reading lacks demotes it for nothing
            continue
    return frozenset(out)


# SWAP_CEILING_PCT: a signer whose swap is at or over this share of its swap total comes after every other one, like an
# overloaded one, and never takes the hedge. Evidence (2026-12-16, run 49706277659): the pick pinned an idle signer at
# 03:28:58Z; its runner gate stopped the idle listener at 03:29:06Z (memory pressure) and held it off while swap read
# 17.4 of 19.0 GiB (91%, over the gate's own 90% ceiling: "no job starts here, urgent or pinned ones included"), so
# nightly-next-one waited 9 min for a runner that was not listening. Written by fleet_disk_report as
# hosts.<host>.swap_pct; a host without it demotes for nothing.
SWAP_CEILING_PCT = 85.0


def swapping_hosts(raw: str | None, now: dt.datetime | None = None) -> frozenset[str]:
    return _flagged(raw, now, lambda r: float(r["swap_pct"]) >= SWAP_CEILING_PCT)


def overloaded_hosts(raw: str | None, now: dt.datetime | None = None) -> frozenset[str]:
    return _flagged(raw, now, lambda r: float(r["load1"]) > float(r["cores"]) > 0)


def low_disk_hosts(raw: str | None, now: dt.datetime | None = None) -> frozenset[str]:
    return _flagged(raw, now, lambda r: 0 <= float(r["free_gb"]) < DISK_FLOOR_GB)
# The fallback names no slot (main writes host= empty for it); its host is only the order's first, for the log and for
# holder_host's label-alone jobs, "" with no order configured.
FALLBACK_HOST = HOSTS[0] if HOSTS else ""
FALLBACK_PIN = json.dumps([SIGNER_LABEL], separators=(",", ":"))
ONE_JOB = "nightly-next-one"
PICK_JOB = "pick-nightly-next-signer"
# nightly-next-one's steps from which a holder is finishing (main's scripts/ci/nightly_next_rolling.py FINISH_STEPS;
# tests/test_nightly_next_signer_pick.py checks nightly.yml still has both).
FINISH_STEPS = ("Ask main's nightly-next tick at notarization", "Notarize app ticket through final DMG")
RETRY_TITLE = re.compile(r"^Retry nightly-next \([1-9][0-9]* of [1-9][0-9]*\)$")
RESUME_TITLE = re.compile(r"^Resume nightly-next\b")
WAITING = ("queued", "pending", "waiting", "requested")
# LONG_TAIL_IS_A_BUILD (goal nightly-30min, 2026-12-07): sign-live-code-variant takes the whole signer Mac (glaeda's
# EXCLUSIVE_CLASS) for 22 to 71 min (runs 47855180202, 47848780823, 47842310441: overlay download, graft, notarize,
# publish), not the minutes a dSYM or delta tail takes. Run 47855180202's pick (15:33Z) read signer A, held by run
# 47848780823's sign-live-code-variant, and signer B, held by a short tail, both as "busy only with a signer tail job";
# the tie went to the host name, so signer A won and nightly-next-one waited 58 min (15:42Z to 16:39Z) while signer B
# was free within minutes. Such a host now ranks with the building ones, by the tail's start.
LONG_TAIL_JOBS = ("sign-live-code-variant",)
# BUSY_PIN_REFUSED (2026-12-11): step 2 ranked a host whose signer runner was busy as "busy only with a signer tail
# job" whatever that job was. Run 48818665228's pick (16:28Z) pinned nightly-next-one to signer A,
# busy since 16:16Z with a job that was no tail: the build sat queued 48 min while 6 other signer carriers were idle
# (the pin names one runner, so no other carrier can take it). A signer runner whose in_progress job has run longer
# than BUSY_PIN_MAX_S is no short tail: its host is not ranked, so with no other host the pick is the signer label
# alone (FALLBACK_PIN: any signer carrier, never a wider set).
BUSY_PIN_MAX_S = 30 * 60
# LONG_DRAIN_REFUSED (2026-12-09): a free signer that must drain waits in glaeda's runner hook, which refuses
# nightly-next-one after NEXT_ONE_DRAIN_WAIT_S (600 s) if an earlier job still runs on the Mac (a guard, kept as is).
# Run 48365329391's pick took signer A at 17:52Z ("the build first drains" its trusted-main runner), whose
# trusted-main runner ran the scheduled main nightly's build-nightly-app (run 48360480997, 17:22:55Z to 18:09:47Z);
# the hook refused nightly-next-one 148528717668 at 18:03:31Z and the loop retried. A drain behind a build in
# LONG_DRAIN_JOBS outlasts that bound, so such a host is no free signer: it ranks after every host the build can
# queue behind (a busy signer runner queues the job in GitHub, with no hook wait). The pick reads the open runs of
# nightly.yml off nightly-next only when some signer Mac must drain, so the usual pick makes no extra call.
# build-nightly-app runs in nightly-build-app.yml, so the jobs API names it "build-nightly-app / build-nightly-app".
LONG_DRAIN_JOBS = ("build-nightly-app", "build-nightly-app / build-nightly-app", "build-sign-notarize-nightly")
MAX_DRAIN_RUNS = 6
# TRUSTED_MAIN_DRAIN (nightly-next runs 49082448293 and 49108732801, 2026-12-13): a signer Mac's trusted-main runner
# runs main's seed and build-nightly-app back to back (signer B, 12-12..13: seed p50 1279 s, max 3097 s;
# build-nightly-app p50 2867 s; only the Ghostty helper, p50 83 s, is short). A seed is in no nightly.yml run, so
# LIVE_MAIN_BUILDS never names it, and the pick took that Mac as "an idle signer" that "first drains" it; the hook
# refused nightly-next-one after NEXT_ONE_DRAIN_WAIT_S. The hook's job log has 14 such refusals 12-08..13, all on
# that one signer Mac, behind its trusted-main runner (none on the two other signers read). So a busy trusted-main
# runner is a long drain by its name alone.
TRUSTED_MAIN_RUNNER = re.compile(r"-trusted-main(?:-[0-9]+)?$")
TRUSTED_MAIN_DRAIN = "a trusted-main job: a main seed or build, past the hook's 600 s drain bound"
RUNNER_PIN = re.compile(r"^(?:cmux|glaeda)-runner-[a-z0-9._-]+$")
READ_TIMEOUT = 10.0
# Off-signer builds plus post-feed tail jobs (build-live-code-variant, signer-shadow-compare)
# routinely keep 7-12 nightly-next loop runs open at once; run 49694894161 had 8 open runs,
# tripped the old cap of 6, fell back to the unpinned signer label, and waited 275 s in Set up
# runner on a busy signer (vs 18 s on run 49700951202 when the pick succeeded).
MAX_RUNS = 16
# The newest finished loop runs read for each host's last nightly-next-one outcome (one jobs listing each).
RECENT_DONE = 2
# Corrupt-workspace quarantine (CORRUPT_WORKSPACE_QUARANTINE_SECONDS = 60 min) can be pushed off a 2-run
# finished window within minutes when sibling runs yield or finish on other hosts: scan up to CORRUPT_DONE
# recent finished runs (bounded to those completed within the quarantine window after the first RECENT_DONE).
CORRUPT_DONE = 6
# Successful Release is an advisory proxy for host-local package and compiler state. After two hours, use the
# configured host order when there is no newer receipt.
RELEASE_BUILD_STEP = "Build nightly app (Release)"
# Installed prebuilds took 17-21s over LAN vs 162-529s via artifacts. This is a tie-break only.
PREBUILT_TAKE_STEP = "Take the prebuilt app"
PREBUILT_INSTALL_STEP = "Install the prebuilt app"
FAST_TAKE_SECONDS = 60
RECENT_RELEASE_MAX_AGE_SECONDS = 2 * 60 * 60
# The census's age the pick accepts. vars are read when the run starts, and the pick runs after resolve (~13 min):
# runs 44990363506, 44992267457 and 44993740115 (2026-11-22) read censuses 30, 36 and 23 min old against the pool's
# 5 min, so every pick fell back and every build queued in one signer's group, one at a time. The pick
# reads which signer runners are online and busy from the census, and the nightly-next-one builds holding or
# waiting for each host from the live jobs listing; an older census can pin a runner that went offline since.
CENSUS_MAX_AGE_SECONDS = 50 * 60
# LIVE_RUNNERS_FOR_A_PIN (run 49306324606, 2026-12-14): the census is the one vars held when the run STARTED, so the
# pick (~18 min later) read a census from before one signer Mac's runners went offline (its login session ended),
# pinned nightly-next-one to a runner of that Mac, and the build sat queued with nothing to re-pick it while the other
# signer published newer nightlies. A pin names one runner, so it is made only on runner state at most
# LIVE_REQUIRED_AFTER_SECONDS old: an older census is replaced by a live read of the runners (LIVE_RUNNERS_TOKEN, the
# routing App with Self-hosted runners: read), and when that read is not possible the pick is the label alone, which
# any online signer takes.
LIVE_REQUIRED_AFTER_SECONDS = pool.RUNNER_STATE_MAX_AGE_SECONDS


def census_age_seconds(document: Mapping[str, Any], now: dt.datetime | None) -> float:
    generated = pool.parse_time(str(document.get("generated_at") or ""))
    if generated is None or generated.tzinfo is None:
        return float("inf")
    return ((now or dt.datetime.now(dt.timezone.utc)) - generated).total_seconds()


def live_runners(repo: str, token: str) -> list[Mapping[str, Any]]:
    """The runners as the runner API lists them now (the census's sources, no census): raises when unreadable."""
    if not token:
        raise LookupError("no LIVE_RUNNERS_TOKEN to read which signer runners are online now")
    # Repository and group pages share one read budget. Leave the rest of the pick step for job listings.
    started = time.monotonic()
    left = gh_http.deadline_left()
    budget = READ_TIMEOUT if left is None else min(READ_TIMEOUT, left)
    return list(pool.GitHub(token, repo, deadline=started + budget).runners(use_state=False))


def with_live(runners: Sequence[Mapping[str, Any]], live: Sequence[Mapping[str, Any]]) -> list[Mapping[str, Any]]:
    """The live listing, plus the census's tallied rows (id 0: groups the census sums, never a signer runner)."""
    if not any(labels_of(r) & set(SIGNER_LABELS) for r in live):
        raise LookupError("the live runner listing has no signer runner")
    return [*live, *(r for r in runners if r.get("id") == 0)]


def loop_run(run: Mapping[str, Any], finished: bool = False) -> bool:
    """A nightly.yml run on nightly-next whose nightly-next-one takes a slot group: a push (not a resume) or the
    loop's retry dispatch. Every other run's nightly-next-one is run-scoped. Open runs only, or with finished, only
    completed ones."""
    if run.get("head_branch") not in (None, "nightly-next") or (run.get("status") == "completed") != finished:
        return False
    title = str(run.get("display_title") or "")
    if run.get("event") == "push":
        return not RESUME_TITLE.match(title)
    return run.get("event") == "workflow_dispatch" and bool(RETRY_TITLE.match(title))


def finishing(job: Mapping[str, Any]) -> bool:
    return job.get("status") == "in_progress" and any(
        step.get("name") in FINISH_STEPS and (step.get("status") == "in_progress" or step.get("status") == "completed"
                                              and step.get("conclusion") in ("success", "failure"))
        for step in job.get("steps") or [])


def active_signer_label(env: Mapping[str, str] | None = None) -> str:
    """The signer label emitted in pins: NIGHTLY_SIGNER_LABEL when set to an allowed signer label, else SIGNER_LABEL."""
    requested = str((env or os.environ).get("NIGHTLY_SIGNER_LABEL") or "").strip()
    return requested if requested in SIGNER_LABELS else SIGNER_LABEL


def pin_for(runner: str, signer_label: str | None = None) -> str:
    """The runs-on pin for one signer runner: the literal signer label first, then that runner's own label."""
    label = pool.runner_label(runner)
    if not RUNNER_PIN.fullmatch(label):
        raise ValueError(f"runner label {label!r} is not a glaeda runner label")
    first = signer_label if signer_label in SIGNER_LABELS else active_signer_label()
    return json.dumps([first, label], separators=(",", ":"))


def pin_runner_label(pin: str) -> str:
    """Return the host-specific runner label in a pin, or an empty string for the label-only fallback."""
    try:
        labels = json.loads(pin)
    except (TypeError, ValueError):
        return ""
    if not isinstance(labels, list):
        return ""
    return next((str(label) for label in labels if RUNNER_PIN.fullmatch(str(label))), "")


def live_carrier_labels(runners: Any) -> set[str]:
    """Labels carried by online runners in the live Actions runners response."""
    if not isinstance(runners, list):
        raise ValueError("Actions runners response has no runner list")
    labels: set[str] = set()
    for runner in runners:
        if not isinstance(runner, Mapping) or runner.get("status") != "online":
            continue
        raw_labels = runner.get("labels")
        if not isinstance(raw_labels, list):
            raise ValueError("Actions runner has no labels")
        for label in raw_labels:
            if isinstance(label, Mapping) and isinstance(label.get("name"), str):
                labels.add(label["name"])
    return labels


def pin_has_live_carrier(pin: str, runners: Any) -> bool:
    """A host-specific pin is usable only while its runner label has an online carrier."""
    label = pin_runner_label(pin)
    return bool(label) and label in live_carrier_labels(runners)


GUEST_POOL_LABEL = "glaeda-trusted-next-compile-guest"


def guest_pin_for(host: str, pin: str, carriers: "set[str] | None" = None) -> str:
    """The compile-only guest runner on the Mac the signer pick took, or "" when the pick is the label-alone fallback
    (no known Mac: a guest could compile on a different Mac than the one that signs). hq compile-guest-runner.sh installs it.
    With carriers (the labels of the census runners that are not offline), "" too when no runner carries this Mac's
    guest label: a job asking for a label nobody carries sits queued for hours for a head start nobody gets."""
    if carriers is not None and f"glaeda-host-{host}-compile-guest" not in carriers:
        return ""
    if not HOST_NAME.fullmatch(host or "") or pin == FALLBACK_PIN:
        return ""
    try:  # the guest goes to the Mac the pin names, never a host the pin does not
        labels = [str(label) for label in json.loads(pin)]
    except (ValueError, TypeError):
        return ""
    if not any(label.startswith(pool.RUNNER_LABEL_PREFIX) and member(label[len(pool.RUNNER_LABEL_PREFIX):]) == host
               for label in labels):
        return ""
    return json.dumps([GUEST_POOL_LABEL, f"glaeda-host-{host}-compile-guest"], separators=(",", ":"))


def labels_of(runner: Mapping[str, Any]) -> set[str]:
    return pool.runner_labels(runner)


def signers(runners: Sequence[Mapping[str, Any]]) -> dict[str, list[Mapping[str, Any]]]:
    """Every signer host -> its runners carrying the signer label and their own runner label: HOSTS first (in that
    order, even with no runner listed), then any other census host with a signer runner, by name."""
    out: dict[str, list[Mapping[str, Any]]] = {host: [] for host in HOSTS if host not in EXCLUDED}
    extra: dict[str, list[Mapping[str, Any]]] = {}
    for runner in runners:
        name = str(runner.get("name") or "")
        host = member(name)
        if HOST_NAME.fullmatch(host) and host not in EXCLUDED and (labels_of(runner) & set(SIGNER_LABELS)) \
                and pool.runner_label(name) in labels_of(runner):
            (out if host in out else extra).setdefault(host, []).append(runner)
    return {**out, **dict(sorted(extra.items()))}


def signer_hosts(runners: Sequence[Mapping[str, Any]]) -> list[str]:
    return list(signers(runners))


def holder_host(job: Mapping[str, Any], names: Sequence[str]) -> str:
    """The host a nightly-next-one holds or waits for: its runner's, else its pin's, else FALLBACK_HOST (a job on
    the label alone, the fallback pick's host)."""
    runner = str(job.get("runner_name") or "")
    if runner and member(runner):
        return member(runner)
    for label in job.get("labels") or []:
        label = str(label)
        if not label.startswith(pool.RUNNER_LABEL_PREFIX):
            continue
        for name in names:
            if pool.runner_label(name) == label:
                return member(name)
        guess = member(label[len(pool.RUNNER_LABEL_PREFIX):])
        if guess:
            return guess
    return FALLBACK_HOST


def failed_last(jobs: Sequence[Mapping[str, Any]], names: Sequence[str]) -> set[str]:
    """The HOSTS whose newest finished nightly-next-one (jobs newest first) failed: a host that just broke a build.
    Why: 2026-11-27 the pick sent nightly-next-one to one signer four runs running ("an idle signer") while each
    crashed Xcode's build service there (runs 46074261734, 46076637784, 46079235693); with a second signer free,
    the next build goes to it instead."""
    seen: dict[str, str] = {}
    for job in jobs:
        if job.get("name") != ONE_JOB or job.get("status") != "completed" or not job.get("runner_name"):
            continue
        host = holder_host(job, names)
        if host and host not in seen and job.get("conclusion") in ("success", "failure"):
            seen[host] = str(job.get("conclusion"))
    return {host for host, conclusion in seen.items() if conclusion == "failure"}


# CORRUPT_WORKSPACE_STEP: nightly-next-one's "Refuse a corrupt runner workspace" step fails when the signer's reused
# workspace lost its tree or index (2026-12-10: ten runs in a row went to it and failed at scripts/ci). Such a
# host is not a slower choice, like a failed last build, but a broken one: it is left out of the pick and the hedge
# for CORRUPT_WORKSPACE_QUARANTINE_SECONDS after that failure, by which time the runner hook's reset and the fleet's
# runner-workspace-guard sweep (every 10 min) have rebuilt or moved the workspace. When every signer is quarantined,
# the pick keeps them all, as before (a quarantine never leaves the nightly with no signer).
CORRUPT_WORKSPACE_STEP = "Refuse a corrupt runner workspace"
CORRUPT_WORKSPACE_QUARANTINE_SECONDS = 60 * 60


def corrupt_workspace_hosts(jobs: Sequence[Mapping[str, Any]], names: Sequence[str],
                            now: dt.datetime) -> dict[str, str]:
    """{host: runner} for the hosts whose newest finished job on that host (jobs newest first) failed at
    CORRUPT_WORKSPACE_STEP within CORRUPT_WORKSPACE_QUARANTINE_SECONDS. Matches any job carrying that step
    (nightly-next-one, nightly-next-hedge, etc.) so a corrupt workspace on any lane quarantines the host."""
    seen: set[str] = set()
    out: dict[str, str] = {}
    for job in jobs:
        if job.get("status") != "completed" or not job.get("runner_name"):
            continue
        steps = job.get("steps") if isinstance(job.get("steps"), list) else []
        corrupt_failed = any(isinstance(s, Mapping) and s.get("name") == CORRUPT_WORKSPACE_STEP
                             and s.get("conclusion") == "failure" for s in steps)
        if not corrupt_failed and job.get("name") != ONE_JOB:
            continue
        host = holder_host(job, names)
        if not host or host in seen:
            continue
        seen.add(host)
        if not corrupt_failed:
            continue
        try:
            done = dt.datetime.fromisoformat(str(job.get("completed_at")).replace("Z", "+00:00"))
        except (TypeError, ValueError):
            done = now  # no time: count it as just now
        if 0 <= (now - done).total_seconds() <= CORRUPT_WORKSPACE_QUARANTINE_SECONDS:
            out[host] = str(job.get("runner_name"))
    return out


def recent_product_hosts(jobs: Sequence[Mapping[str, Any]], now: dt.datetime) -> tuple[set[str], set[str]]:
    """Recent local builds and quick installed prebuilds, newest completed signer job per host first."""
    seen: set[str] = set()
    warm: set[str] = set()
    fast: set[str] = set()
    for job in jobs:
        if job.get("name") != ONE_JOB or job.get("status") != "completed":
            continue
        host = member(str(job.get("runner_name") or ""))
        if not host or host in seen:
            continue
        seen.add(host)
        steps = job.get("steps")
        if job.get("conclusion") != "success" or not isinstance(steps, list):
            continue
        successful = {str(step.get("name")): step for step in steps if isinstance(step, Mapping)
                      and step.get("status") == "completed" and step.get("conclusion") == "success"}
        for name in (RELEASE_BUILD_STEP, PREBUILT_TAKE_STEP):
            step = successful.get(name)
            if not step:
                continue
            completed = pool.parse_time(str(step.get("completed_at")))
            if (not completed or not completed.tzinfo
                    or not 0 <= (now - completed).total_seconds() <= RECENT_RELEASE_MAX_AGE_SECONDS):
                continue
            if name == RELEASE_BUILD_STEP:
                warm.add(host)
            elif PREBUILT_INSTALL_STEP in successful:  # a successful no-op take also reports success
                started = pool.parse_time(str(step.get("started_at")))
                if started and started.tzinfo and 0 < (completed - started).total_seconds() <= FAST_TAKE_SECONDS:
                    fast.add(host)
    return warm, fast


def pending_picks(jobs_by_run: Mapping[Any, Sequence[Mapping[str, Any]]], own: tuple[str, int]) -> list[tuple[str, int]]:
    """(started_at, job id) of each other open loop run's pick-nightly-next-signer that started before own
    ((started_at, job id), so a tie goes to the lower job id) and whose run has no nightly-next-one job yet: a pick whose claim no listing shows."""
    out = []
    for jobs in jobs_by_run.values():
        if any(job.get("name") == ONE_JOB for job in jobs):
            continue
        for job in jobs:
            started = str(job.get("started_at") or "")
            if job.get("name") == PICK_JOB and job.get("status") in ("in_progress", "completed") and started \
                    and job.get("conclusion") in (None, "", "success") and (started, int(job.get("id") or 0)) < own:
                out.append((started, int(job.get("id") or 0)))
    return sorted(out)


# WHOLLY_IDLE_FIRST (goal nightly-30min, 2026-12-01): nightly-next-one takes the whole Mac (glaeda's EXCLUSIVE_CLASS), so
# before its first step it waits for every other job on that Mac to end, not only the signer runners'. The pick
# counted a host free from its signer runners alone, so a free signer whose Mac was mid-way through a trusted-main
# DerivedData seed was as good as a wholly idle one: nightly-next-one run 46594107161's job 142466895617 on one signer
# waited 393 s in "Set up runner" (07:12:59Z to 07:19:35Z) for seed job 142465147304 on that Mac's trusted-main
# runner (07:08:56Z to 07:19:34Z), and the other signer's 04:09Z build waited 541 s the same way. Among free signers, a host with no
# other busy runner goes first within the same health tier. A free signer that must drain still beats a host with a
# build on it.
# LIVE_JOBS_ARE_BUSY (cmux#77194, ported here by RFD 0269): the census is refreshed periodically, so a job that
# started after it (a sign variant on a sibling runner) left its Mac looking idle and the pick or the hedge took an
# occupied Mac. The holders the pick already fetched name each in_progress job's runner; those count as busy too.
def busy_runner_names(runners: Sequence[Mapping[str, Any]],
                      jobs: Sequence[Mapping[str, Any]]) -> set[str]:
    """Busy census runners plus every runner an in_progress job runs on (the census may predate the job's start)."""
    names = {str(runner["name"]) for runner in runners if runner.get("busy") and runner.get("name")}
    names.update(str(job["runner_name"]) for job in jobs
                 if job.get("status") == "in_progress" and job.get("runner_name"))
    return names


def drain_holders(busy_names: set[str],
                  by_host: Mapping[str, Sequence[Mapping[str, Any]]]) -> dict[str, list[str]]:
    """Every signer host -> the busy runners on that Mac that are not its signer runners (sorted names): the jobs a
    nightly-next-one picked there waits on before it starts."""
    signer_names = {str(runner.get("name")) for found in by_host.values() for runner in found}
    out: dict[str, list[str]] = {host: [] for host in by_host}
    for name in sorted(busy_names - signer_names):
        host = member(name)
        if host in out:
            out[host].append(name)
    return out


# DEAD_PIN: a waiting nightly-next-one pinned to a runner label that no online census runner carries never starts:
# run 48230210811's build waited from 04:45Z on a runner label after that runner left the fleet
# (2026-12-09), and the pick kept counting it as a claim on its Mac. Such a job holds nothing.
def dead_pin(job: Mapping[str, Any], runners: Sequence[Mapping[str, Any]]) -> bool:
    if job.get("status") not in WAITING or job.get("runner_name"):
        return False
    pinned = [str(label) for label in job.get("labels") or [] if str(label).startswith(pool.RUNNER_LABEL_PREFIX)]
    if not pinned:
        return False
    live = set()
    for runner in runners:
        if str(runner.get("status") or "online") == "online":
            live.update(labels_of(runner))
    return not any(label in live for label in pinned)


def long_held(online: Sequence[Mapping[str, Any]], jobs: Sequence[Mapping[str, Any]], now: dt.datetime) -> bool:
    """BUSY_PIN_REFUSED: some in_progress job on one of these signer runners started more than BUSY_PIN_MAX_S ago."""
    names = {str(r.get("name")) for r in online}
    for job in jobs:
        if job.get("status") != "in_progress" or str(job.get("runner_name") or "") not in names:
            continue
        if job.get("name") in LONG_TAIL_JOBS:
            continue  # ranked with the builds by LONG_TAIL_IS_A_BUILD
        try:
            started = dt.datetime.fromisoformat(str(job.get("started_at") or "").replace("Z", "+00:00"))
        except ValueError:
            continue
        if (now - started).total_seconds() > BUSY_PIN_MAX_S:
            return True
    return False


def pick(runners: Sequence[Mapping[str, Any]], holders: Sequence[Mapping[str, Any]],
         sick: set[str] | frozenset[str] = frozenset(), pending: int = 0, *,
         warm: set[str] | frozenset[str] = frozenset(),
         fast: set[str] | frozenset[str] = frozenset(),
         long_drains: Mapping[str, str] | None = None,
         now: dt.datetime | None = None) -> tuple[str, str, str]:
    """(host, pin, why) from the census runners and the open loop runs' nightly-next-one jobs.
    Prefer recent fast handoffs and Release builds among free signers with equal health and drain priority.
    Earlier pending picks each take the host the same pick gives them first, as a waiting claim on it."""
    claimed = []
    for _ in range(pending):
        host, pin, _ = pick(runners, [*holders, *claimed], sick, warm=warm, fast=fast,
                            long_drains=long_drains, now=now)
        if pin == FALLBACK_PIN:
            break
        claimed.append({"name": ONE_JOB, "status": "queued", "runner_name": "", "labels": json.loads(pin)})
    if claimed:
        host, pin, why = pick(runners, [*holders, *claimed], sick, warm=warm, fast=fast,
                              long_drains=long_drains, now=now)
        return host, pin, f"{why}; after {len(claimed)} earlier pick(s) whose build job is not listed yet"
    by_host = signers(runners)
    order = sorted(by_host, key=lambda host: host in sick)
    names = [str(r.get("name") or "") for r in runners]
    claims: dict[str, list[Mapping[str, Any]]] = {host: [] for host in by_host}
    for job in holders:
        if job.get("name") != ONE_JOB or job.get("status") not in (*WAITING, "in_progress"):
            continue
        if dead_pin(job, runners):
            continue  # DEAD_PIN: it can never start, so it holds no Mac
        host = holder_host(job, names)
        if host in claims:
            claims[host].append(job)
    online = {host: sorted((r for r in found if r.get("status") == "online"), key=lambda r: str(r.get("name")))
              for host, found in by_host.items()}
    busy_names = busy_runner_names(runners, holders)
    idle = {host: [r for r in found if str(r.get("name")) not in busy_names] for host, found in online.items()}
    busy = {host: any(str(r.get("name")) in busy_names for r in found) for host, found in by_host.items()}
    others = drain_holders(busy_names, by_host)
    long_drains = {**{name: TRUSTED_MAIN_DRAIN for names in others.values() for name in names
                      if TRUSTED_MAIN_RUNNER.search(name)}, **(long_drains or {})}  # TRUSTED_MAIN_DRAIN
    blocked = {host: [f"{name} ({long_drains[name]})" for name in others[host] if name in long_drains]
               for host in by_host}  # LONG_DRAIN_REFUSED
    long_tails: dict[str, list[Mapping[str, Any]]] = {host: [] for host in by_host}
    for job in holders:  # LONG_TAIL_IS_A_BUILD: a long signer tail running (or set up) on a signer Mac
        if job.get("name") in LONG_TAIL_JOBS and job.get("status") == "in_progress" and job.get("runner_name"):
            host = member(str(job.get("runner_name")))
            if host in long_tails:
                long_tails[host].append(job)
    # DRAIN_VS_FINISHING (goal nightly-30min, 2026-12-09): a free signer that must drain waits for every other job on
    # its Mac, for as long as they run; run 48190382536's job sat 43 min in "Set up runner" (23:54:40Z to
    # 00:37:24Z) and the last publish was 23:45Z. A holder that is notarizing or publishing ends in minutes, so a
    # host that would drain loses to a host whose single nightly-next-one is finishing (step 2 takes it, as a waiter).
    finishing_host = any(len(claims[host]) == 1 and finishing(claims[host][0]) and online[host]
                         and claims[host][0].get("status") not in WAITING
                         for host in by_host)
    for host in sorted(order, key=lambda host: (host in sick, bool(others[host]), host not in fast, host not in warm)):
        if others[host] and finishing_host:
            continue
        if idle[host] and not busy[host] and not claims[host] and not blocked[host]:
            runner = str(idle[host][0].get("name"))
            note = "; its last nightly-next-one failed and no healthy signer is free" if host in sick else ""
            if others[host]:
                note += f"; the build first drains {', '.join(others[host])} (no free signer is wholly idle)"
            if host in fast:
                note += ", with a recent fast prebuilt handoff on this host"
            elif host in warm:
                note += ", with a recent successful Release build on this host"
            return host, pin_for(runner), f"`{runner}` on {host}: an idle signer with no nightly-next-one for it{note}"
    now = now or dt.datetime.now(dt.timezone.utc)
    ranked = []
    for host in order:
        if not online[host] or any(job.get("status") in WAITING for job in claims[host]) or len(claims[host]) > 1:
            continue
        runner = str((idle[host] or online[host])[0].get("name"))
        if not claims[host]:
            if not idle[host] and long_held(online[host], holders, now):
                continue  # BUSY_PIN_REFUSED: its signer runners are held by a job past a tail's length
            if blocked[host]:
                ranked.append(((host in sick, 3, "~"), host, runner,
                               f"it must first drain the long build {', '.join(blocked[host])}, past the hook's bound"))
            elif long_tails[host]:
                tail = min(long_tails[host], key=lambda job: str(job.get("started_at") or "~"))
                started = str(tail.get("started_at") or "")
                ranked.append(((host in sick, 2, started or "~"), host, runner,
                               f"its long tail {tail.get('name')} started first ({started or '?'})"))
            elif others[host] and finishing_host:
                ranked.append(((host in sick, 1, "~"), host, runner, f"it must first drain {', '.join(others[host])}"))
            else:
                ranked.append(((host in sick, 0, ""), host, runner, "busy only with a signer tail job"))
            continue
        job = claims[host][0]
        started = str(job.get("started_at") or "")
        held = str(job.get("runner_name") or "")
        if held and any(str(r.get("name")) == held for r in online[host]) and not idle[host]:
            runner = held
        if finishing(job):
            ranked.append(((host in sick, 1, started), host, runner, "its nightly-next-one is notarizing or publishing"))
        else:
            ranked.append(((host in sick, 2, started or "~"), host, runner, f"its nightly-next-one started first ({started or '?'})"))
    if ranked:  # a tie goes to HOSTS order (SIGNER_ORDER), never the host name
        _, host, runner, why = min(ranked, key=lambda entry: (entry[0], order.index(entry[1])))
        return host, pin_for(runner), f"`{runner}` on {host}, no signer is free: {why}"
    return FALLBACK_HOST, FALLBACK_PIN, ("no signer is free and none can take a waiting build without replacing one; "
                                         "the signer label alone, as before")


def hedge(runners: Sequence[Mapping[str, Any]], holders: Sequence[Mapping[str, Any]],
          primary: str, sick: Collection[str] = ()) -> tuple[str, str, str]:
    """(host, pin, why) for the hedge compile on the signer Mac that is not primary, or ("", "", why) when that Mac
    is not wholly free (a busy runner of the host, a nightly-next-one holding or waiting for it, or none online).
    A host in sick (its newest nightly-next-one failed, failed_last) never hedges, as it never takes the retry: a
    hedge there repeats the failure it just showed and holds the Mac its repair or the next build needs."""
    by_host = signers(runners)
    others = [host for host in by_host if host != primary and by_host[host]]
    if primary not in by_host or not others:
        return "", "", f"no hedge: the primary pick {primary!r} is not one signer host, or no other signer has a runner"
    healthy = [host for host in others if host not in sick]
    if not healthy:
        return "", "", f"no hedge: every other signer just failed a nightly-next-one ({', '.join(sorted(others))})"
    others = healthy
    names = [str(r.get("name") or "") for r in runners]
    busy_names = busy_runner_names(runners, holders)
    busy_hosts = {member(name) for name in busy_names}
    free = [host for host in others if host not in busy_hosts
            and not any(job.get("name") == ONE_JOB and job.get("status") in (*WAITING, "in_progress")
                        and holder_host(job, names) == host for job in holders)
            and any(r.get("status") == "online" for r in by_host[host])]
    host = (free or others)[0]
    found = by_host[host]
    if host in busy_hosts:
        return "", "", f"no hedge: {host} is busy (a tail job or a build holds it)"
    if any(job.get("name") == ONE_JOB and job.get("status") in (*WAITING, "in_progress") and holder_host(job, names) == host
           for job in holders):
        return "", "", f"no hedge: a nightly-next-one holds or waits for {host}"
    idle = sorted((r for r in found if r.get("status") == "online"), key=lambda r: str(r.get("name")))
    if not idle:
        return "", "", f"no hedge: no signer runner of {host} is online"
    runner = str(idle[0].get("name"))
    return host, pin_for(runner), f"`{runner}` on {host}: wholly free"


def api_get(repo: str, tokens: Sequence[str]) -> Callable[[str], Any]:
    """A reader that sends each request as the first token that still has budget: a 403 or 429 moves to the next."""
    remaining = [token for token in tokens if token]
    retried: set[str] = set()
    lock = threading.Lock()

    def get(path: str) -> Any:
        while True:
            with lock:
                token = remaining[0]
            request = urllib.request.Request(f"https://api.github.com/repos/{repo}/{path}", headers={
                "Accept": "application/vnd.github+json", "Authorization": f"Bearer {token}",
                "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "cmux-nightly-next-signer-pick"})
            try:
                if deadline_http.request is _ORIG_DEADLINE_REQUEST:
                    _, body, _ = _HTTP_POOL.request(request, READ_TIMEOUT, follow_redirects=False, raise_errors=True)
                else:
                    _, body, _ = deadline_http.request(request, READ_TIMEOUT, follow_redirects=False, raise_errors=True)
            except urllib.error.HTTPError as error:
                if error.code in (403, 429):
                    with lock:
                        if remaining[0] != token:
                            continue
                        if len(remaining) > 1:
                            remaining.pop(0)
                            continue
                raise
            except deadline_http.RequestTimeout:
                # A slow answer (run 48181025488, 2026-12-08: "reading the answer: past the 10 s deadline") moves to
                # the next token once, as a 403 does; with none left the pick falls back.
                with lock:
                    if remaining[0] != token:
                        continue
                    if len(remaining) > 1:
                        remaining.pop(0)
                        continue
                    # TIMEOUT_RETRIES_ONCE (run 48249091382, 2026-12-09): with no other token left the pick fell back to the
                    # label alone, GitHub handed nightly-next-one to a signer whose trusted-main runner was mid-seed, and
                    # the job was refused after its 10 min drain (07:12:31Z to 07:23:24Z): a 30 min stall from one slow
                    # read. A timeout is not a budget answer, so the last token retries the same read once first.
                    if path not in retried:
                        retried.add(path)
                        continue
                raise
            return json.loads(body)
    return get


# EARLIER_VERDICT (2026-12-13): a pending pick that already finished printed its verdict in its log, and that verdict,
# not a replay, is the host its build will wait for. Run 49109905917's pick (12:59:17Z) replayed the earlier pick of run
# 49109245743 (12:58:38Z) on a newer census: the replay gave the earlier build signer B (free by then), so this pick took
# signer A "busy only with a signer tail job", while the earlier pick had really taken signer A. Both builds then shared
# signer A's nightly-next-one-push-<host> group, and the second waited 28 min (12:59:56Z to 13:27:36Z) while its own hedge line read
# "signer B ... wholly free". NIGHTLY then pointed 26 commits behind feat-cmux-next (pointer run 49115251689).
VERDICT = re.compile(r"nightly-next signer: host=(\S*) pin=(\[[^\]]*\])")
LOG_MAX_BYTES = 4_000_000


def api_log(repo: str, tokens: Sequence[str]) -> Callable[[int], str]:
    """A reader of one job's log text (GitHub answers with a redirect to the log blob; the token stays on api.github.com)."""
    def log(job_id: int) -> str:
        kept = glaeda_log.cached_job_log(repo, job_id)  # the host's job-log cache kept it: no API call
        if kept is not None:
            return kept
        last: Exception | None = None
        for token in [token for token in tokens if token]:
            request = urllib.request.Request(f"https://api.github.com/repos/{repo}/actions/jobs/{int(job_id)}/logs",
                                             headers={"Accept": "application/vnd.github+json",
                                                      "X-GitHub-Api-Version": "2022-11-28",
                                                      "User-Agent": "cmux-nightly-next-signer-pick"})
            request.add_unredirected_header("Authorization", f"Bearer {token}")
            try:
                # A transport error can name the signed redirect. take_verdicts reports only the error type.
                _, body, _ = gh_http.request(request, READ_TIMEOUT, follow_redirects=True, max_bytes=LOG_MAX_BYTES,
                                             raise_errors=True, budget_s=READ_TIMEOUT, log=lambda _: None)
                return body.decode("utf-8", "replace")
            except urllib.error.HTTPError as error:
                last = error
                if error.code in (403, 429):
                    continue
                raise
        raise last or LookupError("no token to read a job log")
    return log


def earlier_verdict(text: str) -> str | None:
    """The pin an earlier pick printed (its last verdict line), or None when its log has none."""
    found = VERDICT.findall(text or "")
    if not found:
        return None
    pin = found[-1][1]
    try:
        labels = json.loads(pin)
    except ValueError:
        return None
    if not isinstance(labels, list) or not labels or labels[0] not in SIGNER_LABELS or not all(isinstance(x, str) for x in labels):
        return None
    return json.dumps(labels, separators=(",", ":"))


# LIVE_MAIN_BUILDS (nightly-next runs 49061041681 and 49061506926, 2026-12-13): LONG_DRAIN_REFUSED found the Macs that
# must drain from the census and the loop runs' jobs only, and read the open nightly.yml runs off nightly-next only
# when one did. The census may be up to CENSUS_MAX_AGE_SECONDS old and a main build is in no loop run, so the
# scheduled main nightly's build-nightly-app that started on a signer Mac's trusted-main runner after the census left
# that Mac looking wholly idle: the pick took it twice ("an idle signer", no drain note), the runner hook refused both
# nightly-next-one jobs after its 600 s drain bound, and the build ran 40 min. The pick now always reads the open
# nightly.yml runs off nightly-next for their running LONG_DRAIN_JOBS and counts each one's runner busy (as
# LIVE_JOBS_ARE_BUSY does for loop jobs), so that Mac ranks with the hosts drained behind a build.
# SIGNER_CONTENTION (nightly-next runs 49472809056 and 49474947506, 2026-12-15): the pick pinned nightly-next-one to a
# signer runner as "an idle signer with no nightly-next-one for it" while rc/v2.0.0 run 49401538246's
# generate-nightly-deltas held that very runner (since 05:45Z; the census predated it), and that Mac's second signer
# runner sat idle. LIVE_MAIN_BUILDS kept only LONG_DRAIN_JOBS, so an rc delta or tail job held nothing. Every live
# job (with a runner) of those runs now counts its runner busy; long_drain_runners still keeps the long builds alone.
# A job on a signer runner the census showed idle prints one loud line (contention_lines).
def main_long_builds(own: str, get: Callable[[str], Any]) -> list[Mapping[str, Any]]:
    """LIVE_MAIN_BUILDS: the in_progress jobs (with a runner) of the open nightly.yml runs off nightly-next, other
    than own (SIGNER_CONTENTION). Advisory: a failed read is [] and keeps the pick without them."""
    out: list[Mapping[str, Any]] = []
    try:
        others = get("actions/workflows/nightly.yml/runs?" + urllib.parse.urlencode(
            {"status": "in_progress", "per_page": 20}))["workflow_runs"]
        runs = [run for run in others if run.get("head_branch") != "nightly-next" and str(run.get("id")) != own]
        targets = runs[:MAX_DRAIN_RUNS]

        def fetch_jobs(run: Mapping[str, Any]) -> Sequence[Mapping[str, Any]]:
            return get(f"actions/runs/{int(run['id'])}/jobs?filter=latest&per_page=100")["jobs"]

        if len(targets) == 1:
            batches = [fetch_jobs(targets[0])]
        elif targets:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(targets))) as executor:
                batches = list(executor.map(fetch_jobs, targets))
        else:
            batches = []
        for jobs in batches:
            for job in jobs:
                if job.get("status") == "in_progress" and job.get("runner_name"):
                    out.append(job)  # SIGNER_CONTENTION: every live job holds its runner, not only a long build
    except Exception as error:  # noqa: BLE001
        print(f"::warning title=nightly-next signer pick::long drain read failed ({type(error).__name__})")
        return []
    return out


def long_drain_runners(runners: Sequence[Mapping[str, Any]], holders: Sequence[Mapping[str, Any]],
                       builds: Sequence[Mapping[str, Any]]) -> dict[str, str]:
    """LONG_DRAIN_REFUSED: drain-holder runner -> the LONG_DRAIN_JOBS build it runs (builds: main_long_builds)."""
    by_host = signers(runners)
    drains = {name for names in drain_holders(busy_runner_names(runners, [*holders, *builds]), by_host).values()
              for name in names}
    return {str(job.get("runner_name")): f"{job.get('name')} since {job.get('started_at') or '?'}"
            for job in builds if str(job.get("runner_name") or "") in drains and job.get("name") in LONG_DRAIN_JOBS}


def contention_lines(runners: Sequence[Mapping[str, Any]], builds: Sequence[Mapping[str, Any]]) -> list[str]:
    """SIGNER_CONTENTION: one line per live job of another run on a signer runner the census showed idle."""
    idle = {str(r.get("name")) for found in signers(runners).values() for r in found if not r.get("busy")}
    return [f"nightly signer-contention: {member(str(job.get('runner_name')))} held by run {job.get('run_id') or '?'}/"
            f"{job.get('name')} on {job.get('runner_name')} since {job.get('started_at') or '?'} (the census showed it idle)"
            for job in builds if str(job.get("runner_name") or "") in idle]


def take_verdicts(holders: list, jobs_by_run: Mapping[Any, Sequence[Mapping[str, Any]]],
                  earlier: Sequence[tuple[str, int]], log: Callable[[int], str] | None,
                  pending: int) -> tuple[list, int]:
    """EARLIER_VERDICT: each finished earlier pick whose log names its pin claims that pin as a waiting
    nightly-next-one (the label alone claims no slot); the rest are still replayed (pending). A failed read keeps
    the replay for that pick (advisory)."""
    if log is None:
        return holders, pending
    finished = {int(job.get("id") or 0) for jobs in jobs_by_run.values() for job in jobs
                if job.get("name") == PICK_JOB and job.get("status") == "completed"}
    to_read = [job_id for _, job_id in earlier if job_id in finished]

    def read_one(job_id: int) -> tuple[str | None, Exception | None]:
        try:
            return earlier_verdict(log(job_id)), None
        except Exception as error:  # noqa: BLE001
            return None, error

    if len(to_read) == 1:
        results = [read_one(to_read[0])]
    elif to_read:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(to_read))) as executor:
            results = list(executor.map(read_one, to_read))
    else:
        results = []
    claimed = []
    for job_id, (pin, error) in zip(to_read, results):
        if error is not None:
            print(f"::warning title=nightly-next signer pick::earlier pick {job_id} log read failed ({type(error).__name__})")
            continue
        if pin is None:
            continue
        pending -= 1
        if pin != FALLBACK_PIN:
            claimed.append({"name": ONE_JOB, "status": "queued", "runner_name": "", "labels": json.loads(pin)})
            print(f"nightly-next signer pick: earlier pick {job_id} took {pin}")
    return [*holders, *claimed], max(pending, 0)


def evaluate(env: Mapping[str, str], get: Callable[[str], Any] | None = None,
             now: dt.datetime | None = None) -> tuple[str, str, str]:
    """(host, pin, why); any failure is the fallback (FALLBACK_HOST, the label alone)."""
    return evaluate_all(env, get, now)[0]


def evaluate_all(env: Mapping[str, str], get: Callable[[str], Any] | None = None,
                 now: dt.datetime | None = None, carriers: "set[str] | None" = None,
                 log: Callable[[int], str] | None = None,
                 live_snapshot: list[Mapping[str, Any]] | None = None) -> tuple[tuple[str, str, str], tuple[str, str, str]]:
    """((host, pin, why), (hedge_host, hedge_pin, hedge_why)); any failure is the fallback and no hedge."""
    try:
        repo = env.get("GITHUB_REPOSITORY", "")
        document = pool.runner_state(repo, raw=env.get("CI_RUNNER_STATE", ""), now=now,
                                     max_age_seconds=CENSUS_MAX_AGE_SECONDS)
        # The picker follows the build (3027s into run 49665319698). Even a census older
        # than the 50-minute cutoff can be discarded entirely in favor of the live listing.
        if document is None and (repo != "manaflow-ai/cmux" or not env.get("LIVE_RUNNERS_TOKEN")):
            raise LookupError("no runner state for this repository")
        if get is None:
            tokens = [token for token in (env.get("SPARE_READ_TOKEN", ""), env.get("GITHUB_TOKEN", "")) if token]
            if not tokens:
                raise LookupError("no SPARE_READ_TOKEN or GITHUB_TOKEN to read the open nightly-next runs")
            get = api_get(repo, tokens)
            log = log or api_log(repo, tokens)
        own = str(env.get("GITHUB_RUN_ID") or "")
        listing = get("actions/workflows/nightly.yml/runs?" + urllib.parse.urlencode(
            {"branch": "nightly-next", "per_page": 30}))
        runs = [run for run in listing["workflow_runs"] if loop_run(run) and str(run.get("id")) != own]
        if len(runs) > MAX_RUNS:
            raise LookupError(f"{len(runs)} open nightly-next loop runs (more than {MAX_RUNS})")
        holders = []
        jobs_by_run: dict[int, list[Mapping[str, Any]]] = {}

        def fetch_run_jobs(run: Mapping[str, Any]) -> tuple[int, list[Mapping[str, Any]]]:
            run_id = int(run["id"])
            return run_id, get(f"actions/runs/{run_id}/jobs?filter=latest&per_page=100")["jobs"]

        if len(runs) == 1:
            open_batches = [fetch_run_jobs(runs[0])]
        elif runs:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(runs))) as executor:
                open_batches = list(executor.map(fetch_run_jobs, runs))
        else:
            open_batches = []
        for run_id, run_jobs in open_batches:
            jobs_by_run[run_id] = run_jobs
            holders.extend(run_jobs)
        pending = 0
        if pending_picks(jobs_by_run, ("~", 0)):  # read this run's own pick start only when another pick is pending
            try:  # advisory: a failed read of this run's own pick start keeps the pick without pending picks
                own_jobs = get(f"actions/runs/{int(own)}/jobs?filter=latest&per_page=100")["jobs"]
                mine = next(job for job in own_jobs if job.get("name") == PICK_JOB)
                if mine.get("started_at"):
                    earlier = pending_picks(jobs_by_run, (str(mine["started_at"]), int(mine.get("id") or 0)))
                    pending = len(earlier)
                    holders, pending = take_verdicts(holders, jobs_by_run, earlier, log, pending)
            except Exception as error:  # noqa: BLE001
                print(f"::warning title=nightly-next signer pick::own pick start read failed ({type(error).__name__})")
        done = []
        corrupt_extra = []
        now_dt = now or dt.datetime.now(dt.timezone.utc)
        try:  # the health read is advisory: a failure here keeps the pick, without it
            finished_runs = [run for run in listing["workflow_runs"] if loop_run(run, finished=True)]
            eligible: list[tuple[int, Mapping[str, Any]]] = []
            for idx, run in enumerate(finished_runs[:CORRUPT_DONE]):
                if idx >= RECENT_DONE:
                    stamp = str(run.get("updated_at") or run.get("created_at") or "")
                    try:
                        age = (now_dt - dt.datetime.fromisoformat(stamp.replace("Z", "+00:00"))).total_seconds()
                    except ValueError:
                        age = CORRUPT_WORKSPACE_QUARANTINE_SECONDS + 1
                    if not (0 <= age <= CORRUPT_WORKSPACE_QUARANTINE_SECONDS):
                        continue
                eligible.append((idx, run))
            if len(eligible) == 1:
                finished_batches = [fetch_run_jobs(eligible[0][1])]
            elif eligible:
                with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(eligible))) as executor:
                    finished_batches = list(executor.map(fetch_run_jobs, (r for _, r in eligible)))
            else:
                finished_batches = []
            for (idx, _), (_, run_jobs) in zip(eligible, finished_batches):
                if idx < RECENT_DONE:
                    done.extend(run_jobs)
                else:
                    corrupt_extra.extend(run_jobs)
        except Exception as error:  # noqa: BLE001
            print(f"::warning title=nightly-next signer pick::last-outcome read failed ({type(error).__name__})")
        # A host that just failed in a loop run that is still open counts too (OPEN_RUN_FAILURES): the loop's retry
        # dispatches the next run while the failed one still reports, so a finished-runs-only read missed it and the
        # retry re-picked the very host that had refused it.
        recent = sorted([*(job for job in holders if job.get("status") == "completed"), *done],
                        key=lambda job: str(job.get("completed_at") or ""), reverse=True)
        corrupt_recent = sorted([*recent, *corrupt_extra],
                                key=lambda job: str(job.get("completed_at") or ""), reverse=True)
        builds = main_long_builds(own, get)  # LIVE_MAIN_BUILDS
        # Make the live runner read last, after all job queries. The final online check
        # sees this same full listing, including signers in approved organization groups.
        runners = pool.census_runners(document) if document is not None else []
        age = census_age_seconds(document, now) if document else None
        if age is None or age > LIVE_REQUIRED_AFTER_SECONDS:  # LIVE_RUNNERS_FOR_A_PIN
            reason = "unavailable" if age is None else f"{int(age // 60)} min old"
            try:
                listing_now = live_runners(repo, env.get("LIVE_RUNNERS_TOKEN", ""))
                runners = with_live(runners, listing_now)
                if live_snapshot is not None:
                    live_snapshot.extend(listing_now)
            except Exception as error:  # noqa: BLE001 - no usable runner state: the label alone, below
                raise LookupError(f"census {reason} and no live runner read "
                                  f"({type(error).__name__}: {str(error)[:120]})") from error
            print(f"nightly-next signer pick: census {reason}; runner state read live")
        if carriers is not None:  # the labels a registered, not-offline census runner carries (guest_pin_for)
            for runner in runners:
                if str(runner.get("status") or "online") != "offline":
                    carriers.update(labels_of(runner))
        sick = failed_last(recent, [str(r.get("name") or "") for r in runners])
        overloaded = overloaded_hosts(env.get("NIGHTLY_NEXT_SIGNER_LOAD"), now)
        if overloaded:
            print(f"nightly-next signer pick: load over cores, picked last: {', '.join(sorted(overloaded))}")
        low_disk = low_disk_hosts(env.get("NIGHTLY_NEXT_SIGNER_LOAD"), now)
        if low_disk:
            print(f"nightly-next signer pick: under {DISK_FLOOR_GB:g} GB free, picked last: {', '.join(sorted(low_disk))}")
        swapping = swapping_hosts(env.get("NIGHTLY_NEXT_SIGNER_LOAD"), now)
        if swapping:
            print(f"nightly-next signer pick: swap at or over {SWAP_CEILING_PCT:g}%, picked last and never the hedge: "
                  + ", ".join(sorted(swapping)))
        warm, fast = recent_product_hosts(recent, now_dt)
        corrupt = corrupt_workspace_hosts(corrupt_recent, [str(r.get("name") or "") for r in runners], now_dt)
        if corrupt:
            kept = [r for r in runners if member(str(r.get("name") or "")) not in corrupt]
            if any(signers(kept).get(host) for host in signer_hosts(kept)):
                print("::warning title=nightly-next signer pick::quarantined for a corrupt runner workspace: "
                      + ", ".join(f"{host} ({name})" for host, name in sorted(corrupt.items())))
                runners = kept
            else:
                print("nightly-next signer pick: every signer has a corrupt-workspace failure; keeping them all")
        for line in contention_lines(runners, builds):
            print(f"::warning title=nightly signer-contention::{line}")
        long_drains = long_drain_runners(runners, holders, builds)
        live = [*holders, *builds]
        chosen = pick(runners, live, set(sick) | set(overloaded) | set(low_disk) | set(swapping), pending, warm=warm, fast=fast,
                      long_drains=long_drains)
        if chosen[1] == FALLBACK_PIN:
            return chosen, ("", "", "no hedge: the pick fell back to the signer label alone")
        return chosen, hedge(runners, live, chosen[0], set(sick) | set(swapping))
    except Exception as error:  # noqa: BLE001 - never fail the job: the label alone is the routing before this
        why = f"pick failed ({type(error).__name__}: {str(error)[:200]}); the signer label alone, as before"
        print(f"::warning title=nightly-next signer pick::{why}")
        return (FALLBACK_HOST, FALLBACK_PIN, why), ("", "", "no hedge: the pick failed")


def main(env: Mapping[str, str] = os.environ) -> int:
    carriers: set[str] = set()
    live_snapshot: list[Mapping[str, Any]] = []
    (host, pin, why), (hedge_host, hedge_pin, hedge_why) = evaluate_all(
        env, carriers=carriers, live_snapshot=live_snapshot)
    signer_label = active_signer_label(env)
    fallback_pin = json.dumps([signer_label], separators=(",", ":"))
    if pin == FALLBACK_PIN:
        pin = fallback_pin
    if not (HOST_NAME.fullmatch(host or "") or (host == FALLBACK_HOST and pin == fallback_pin)) \
            or not any(pin.startswith(f'["{lbl}"') for lbl in SIGNER_LABELS):
        host, pin, why = FALLBACK_HOST, fallback_pin, f"refused an unexpected pick ({host!r}, {pin!r})"
        hedge_host, hedge_pin, hedge_why = "", "", "no hedge: the pick was refused"
    if hedge_pin and (not HOST_NAME.fullmatch(hedge_host or "") or hedge_host == host or not any(hedge_pin.startswith(f'["{lbl}",') for lbl in SIGNER_LABELS)):
        hedge_host, hedge_pin, hedge_why = "", "", f"no hedge: refused an unexpected hedge ({hedge_host!r}, {hedge_pin!r})"
    if pin != FALLBACK_PIN:
        try:
            if live_snapshot:
                candidates = live_snapshot
            else:  # a fresh census still needs an independent online check
                repo = env.get("GITHUB_REPOSITORY", "")
                tokens = [token for token in (env.get("SPARE_READ_TOKEN", ""), env.get("GITHUB_TOKEN", "")) if token]
                if not tokens:
                    raise LookupError("no token for live signer-carrier validation")
                live = api_get(repo, tokens)("actions/runners?per_page=100")
                candidates = live.get("runners") if isinstance(live, Mapping) else None
            if not pin_has_live_carrier(pin, candidates):
                raise LookupError(f"selected runner label {pin_runner_label(pin)!r} has no online carrier")
        except Exception as error:  # noqa: BLE001 - fail closed to the label-only signer route
            host, pin, why = FALLBACK_HOST, FALLBACK_PIN, f"live signer-carrier validation failed ({type(error).__name__}: {str(error)[:200]})"
            hedge_host, hedge_pin, hedge_why = "", "", "no hedge: the pick fell back to the signer label alone"
            print(f"::warning title=nightly-next signer pick::{why}")
    guest_pin = guest_pin_for(host, pin, carriers)
    # LABEL_ALONE_IS_RUN_SCOPED (Leo, 2026-12-08: "OVERLAP NOW"): the label alone names no Mac, so it names no slot.
    # nightly.yml's nightly-next-one takes nightly-next-one-push-<host> when host is set, else its run's own group.
    # Writing host=FALLBACK_HOST here put every fallback build in one shared group whatever Mac it ran on: run 48181025488's
    # pick timed out (10 s read), took group nightly-next-one-push-<fallback host> and ran on one signer, so a second fallback (or a
    # real pick of that host) would wait for it while other signers sat free. With host empty, the job queues on the signer
    # label and GitHub hands it the first free signer runner; nothing shares its group, so nothing is replaced.
    slot_host = "" if pin == FALLBACK_PIN else host
    print(f"nightly-next signer: host={host} pin={pin} ({why}); hedge: {hedge_host or 'none'} ({hedge_why})")
    if env.get("GITHUB_OUTPUT"):
        with open(env["GITHUB_OUTPUT"], "a", encoding="utf-8") as handle:
            handle.write(f"host={slot_host}\npin={pin}\nreason={why}\n"
                         f"hedge_host={hedge_host}\nhedge_pin={hedge_pin}\nhedge_reason={hedge_why}\n"
                         f"guest_pin={guest_pin}\n")
    if env.get("GITHUB_STEP_SUMMARY"):
        with open(env["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as handle:
            handle.write(f"\nnightly-next signer: `{host}`, runs-on `{pin}` ({why})\n"
                         f"\nnightly-next hedge compile: `{hedge_host or 'none'}` ({hedge_why})\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
