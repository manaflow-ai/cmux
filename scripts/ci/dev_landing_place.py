#!/usr/bin/env python3
"""Place a feat-cmux-next landing's DEV Release compile on the free owned Mac whose cache is nearest.

Every feat-cmux-next push compiles the cmux NEXT DEV Release app at once (cmux-next.yml,
dev-landing-compile), so the next landing finds a cache a commit or two behind. An owned Mac's
warm state is its host tree (compile-dev-release.sh: one source tree, DerivedData and Xcode
compilation cache per host, under a host lock), so the compile should go to the host that built
the nearest commit. After a host-mode compile the job (and the DEV run's) uploads the artifact
`cmux-next-dev-cas-holder-<host>` (fixed name per host, `overwrite: true`); its run's head_sha,
which GitHub writes, is the commit that host last compiled. Only records from this repository's
feat-cmux-next runs count, so a pull request cannot point a landing anywhere; a wrong or stale
record only costs a colder compile.

The order (the rulebook's routing order):
1. a free owned root runner on the host whose record is nearest (fewest commits either way),
   pinned by its static label `glaeda-runner-<name>` (glaeda gives root runners one; side runners
   have none, so a side runner cannot be pinned to a host);
2. otherwise any free owned runner: the side label when a side runner is free, else a free root
   runner (that host is cold for this tree and warms from now on);
3. otherwise, after looking again every POLL_SECONDS for WAIT_SECONDS (about two minutes), no compile:
   runs_on= is empty and dev-landing-compile is skipped (skipped()). The same at once when owned pools are
   off or the runners cannot be read (no token, an API error). A landing compile only warms a host
   tree for the next landing, and a Blacksmith macOS VM keeps no tree, so it never overflows there:
   the DEV run compiles that commit on its own route (Leo, 2026-10-26, on DEV compiles sitting over an
   hour on Blacksmith's 12 vCPU Macs: "but we have the fleet we have linux blacksmith... why are we
   STILL TALKING ABOUT BLACKSMITH MACOS"). Until then it overflowed to blacksmith-12vcpu-macos-26,
   which started nothing for about a day on 2026-10-28 and again on 2026-10-30.

Placement reserves nothing, so the landings in flight are read once (in_flight()): a root runner
another landing's queued compile is pinned to is not free, and a host where one is compiling holds
its host lock (this compile would fall back to a per-runner tree), so it is not pinned either.

`place` (default) prints runs_on= (JSON for fromJSON, or empty: no compile), runner_label=, pool= (owned|none),
host=, holder_sha=, gap= and reason= for $GITHUB_OUTPUT. Env: ROUTE_TOKEN (also reads the pool snapshot), BLACKSMITH_CANDIDATE
(vars.MACOS_RUNNER_26, the daily's first Blacksmith size), GITHUB_REPOSITORY,
GITHUB_REPOSITORY_ID, GITHUB_RUN_ID, SHA, SIDE_LABEL, WAIT_SECONDS, POLL_SECONDS,
GAP_REPO and GAP_REMOTE (a bare repository and the remote to fetch commits into it).
`gap FROM TO` prints the commits between two commits (either direction), or nothing; every fetch
has a deadline, so a stalled network never holds the job.

`place` with FRESH_LABEL set places a DEV daily's Release compile (cmux-next.yml, dev-daily-place, for
cmux-scheme-compile; place_daily()). Of 15 DEV compiles on 2026-10-28, 4 hit a warm cache, every one on
the same host: the DEV slot label went to whichever slot was idle. It reads one runner listing, nothing
else, and never waits:
1. a host is occupied while any of its runners is busy: whatever holds the host lock runs on one of them,
   so the busy flags cover every holder, with no job names to keep in step;
2. a pick claims a host only when its label resolves to exactly one idle runner: an idle DEV slot or root
   runner pinned by its static label, or the one idle DEV slot when there is only one; the nearest record
   wins, a slot first at equal distance;
3. otherwise the shared DEV slot label when a slot is idle, at once; never the side label, whose queue GitHub hands
   out oldest first, so an idle side runner in the listing is no place in line (run 44941204257, 2026-11-21);
4. an owned class pool with room (owned_room()): its label (the side label's class, glaeda-std-xcode-26.6) while
   a pool snapshot under ROOM_SNAPSHOT_MINUTES old counts fewer jobs queued on the whole family (root, side, gui
   and class labels share its Macs) than the class label has idle runners, so the compile starts at once and
   joins no queue. 2026-11-27 19:29Z-19:54Z: five DEV daily compiles took blacksmith-12vcpu-macos-26, which had
   started nothing for 93 minutes, while glaeda-std-xcode-26.6's p90 wait was 54 s;
5. with nothing owned idle, the Blacksmith macOS label whose queue moves (blacksmith_overflow(): the nightly
   signer's pick, nightly_sign_runner.pick(), from the queue janitor's pool snapshot), the routing order's last
   resort, as nightly-next's app build overflows (nightly_build_runner.blacksmith_route()); 12 vCPU only while no
   Blacksmith macOS job queues (large_blocked(), the cascade's shared-pool rule: hosted#1014). The DEV slot label
   is one or two runners (glaeda-dev-std-xcode-26.6: one busy with feed work and one offline from 10:12Z
   on 2026-11-02, when 15 DEV daily compiles queued there for up to 1.5 h), so a busy slot is no fallback;
6. only while a fresh snapshot sees every Blacksmith macOS label stalled, the shared DEV slot label while a DEV
   slot is online: it waits there behind feed work only (the slots admit nothing else), never at the back of the
   side label's queue, which GitHub hands out oldest first (2026-10-30: five DEV daily compiles queued there
   from 13:55Z behind about 184 PR and side jobs); with no DEV slot online, or the runners unreadable, it prints
   an empty runs_on and the compile keeps its route.
"""
from __future__ import annotations

import datetime as dt
import json
import os
import re
from concurrent.futures import ThreadPoolExecutor
import subprocess
import threading
import sys
import tempfile
import time
from collections.abc import Callable, Mapping, Sequence
from pathlib import Path
from typing import Any
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))

HOLDER_PREFIX = "cmux-next-dev-cas-holder-"
BRANCH = "feat-cmux-next"
COMPILE_JOB = "cmux NEXT DEV Release compile (landing)"
LANDING_WORKFLOWS = ("cmux-next-dev-landing.yml", "cmux-next.yml")
RUNNER_LABEL_PREFIX = "glaeda-runner-"
# A DEV daily placement that places nothing: the compile keeps macos-placement's route.
DAILY_KEEP = {"runs_on": "", "runner_label": "", "pool": "", "host": "", "holder_sha": "", "gap": ""}
SHA = re.compile(r"^[0-9a-f]{40}$")
FETCH_SECONDS = 45
# In-flight landings older than this are not read (a compile takes minutes).
IN_FLIGHT_MINUTES = 60
IN_FLIGHT_RUNS = 10
# owned_room() trusts a family's queued count from a pool snapshot this young at most (the cascade's freshness bound):
# an older one may miss the jobs that took the idle runners since.
ROOM_SNAPSHOT_MINUTES = 15


def host_of(runner_name: str) -> str:
    """The mini a runner instance runs on: `HOST-glaeda-2` or `HOST-2` -> `HOST`."""
    name = runner_name.lower()
    cut = name.rfind("-glaeda")
    if cut > 0:
        return name[:cut]
    cleaned = re.sub(r"-(?:nightly-only(?:-xl)?-[0-9]+|nightly-next)$", "", name)
    if cleaned != name:
        return cleaned
    return re.sub(r"-[0-9]+$", "", name)


def static_label(runner_name: str) -> str:
    """glaeda-cmux-runner's runner_label(): the label only this runner carries."""
    return RUNNER_LABEL_PREFIX + re.sub(r"[^a-z0-9._-]+", "-", runner_name.lower())


def free_runners(runners: Sequence[Mapping[str, Any]], side_label: str,
                 taken: set[str] = frozenset()) -> tuple[list[str], list[str]]:
    """(free root runners that can be pinned, free side runners) of SIDE_LABEL's pool, by name."""
    root_label = side_label.replace("glaeda-side-", "glaeda-root-", 1)
    roots, sides = [], []
    for runner in runners:
        name = str(runner.get("name") or "")
        if not name or runner.get("status") != "online" or runner.get("busy"):
            continue
        labels = {str(label.get("name")) for label in runner.get("labels") or [] if isinstance(label, Mapping)}
        if root_label in labels and static_label(name) in labels:
            if static_label(name) not in taken:
                roots.append(name)
        elif side_label in labels:
            sides.append(name)
    return sorted(roots), sorted(sides)


def in_flight(runs: Sequence[Mapping[str, Any]], jobs_of: Callable[[int], Sequence[Mapping[str, Any]]],
              own_run: str, now: dt.datetime) -> tuple[set[str], set[str]]:
    """(static labels other landings' queued compiles wait on, hosts other landings compile on)."""
    taken, busy_hosts = set(), set()
    recent = []
    for run in runs:
        created = str(run.get("created_at") or "")
        try:
            age = now - dt.datetime.fromisoformat(created.replace("Z", "+00:00"))
        except ValueError:
            continue
        if str(run.get("id")) != own_run and age < dt.timedelta(minutes=IN_FLIGHT_MINUTES):
            recent.append(run)
    top_runs = recent[:IN_FLIGHT_RUNS]
    if len(top_runs) > 1:
        with ThreadPoolExecutor(max_workers=min(6, len(top_runs))) as pool:
            all_jobs = list(pool.map(lambda r: jobs_of(int(r["id"])), top_runs))
    else:
        all_jobs = [jobs_of(int(r["id"])) for r in top_runs]
    for jobs in all_jobs:
        for job in jobs:
            if job.get("name") != COMPILE_JOB:
                continue
            if job.get("status") in ("queued", "waiting", "pending", "requested"):
                taken.update(label for label in job.get("labels") or [] if str(label).startswith(RUNNER_LABEL_PREFIX))
            elif job.get("status") == "in_progress" and job.get("runner_name"):
                busy_hosts.add(host_of(str(job["runner_name"])))
    return taken, busy_hosts


def holder_sha(artifacts: Sequence[Mapping[str, Any]], host: str, repository_id: str) -> str:
    """The commit `host` last compiled: its newest trusted holder record's run head_sha, or ""."""
    trusted = []
    for item in artifacts:
        run = item.get("workflow_run") or {}
        if item.get("name") != HOLDER_PREFIX + host or item.get("expired"):
            continue
        if str(run.get("repository_id")) != repository_id or str(run.get("head_repository_id")) != repository_id:
            continue
        if run.get("head_branch") != BRANCH or not SHA.match(str(run.get("head_sha") or "")):
            continue
        trusted.append(item)
    trusted.sort(key=lambda item: str(item.get("created_at") or ""), reverse=True)
    return str(trusted[0]["workflow_run"]["head_sha"]) if trusted else ""


def git(repo: str, *args: str, timeout: float = 20) -> subprocess.CompletedProcess | None:
    try:
        return run_bounded(["git", "-C", repo, *args], capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None


def fetch_commits(repo: str, remote: str, sha: str) -> None:
    """Commits only (no trees or blobs) of sha's last 300, bounded by FETCH_SECONDS."""
    if repo and remote and SHA.match(sha):
        # A depth flag only in an already-shallow checkout: in a full clone it would make every
        # worktree sharing the git directory shallow.
        is_shallow = git(repo, "rev-parse", "--is-shallow-repository")
        depth = ["--depth=300"] if is_shallow and is_shallow.stdout.strip() == "true" else []
        git(repo, "fetch", "-q", "--no-tags", "--filter=tree:0", *depth, remote, sha, timeout=FETCH_SECONDS)


def has_commit(repo: str, sha: str) -> bool:
    result = git(repo, "cat-file", "-e", f"{sha}^{{commit}}")
    return bool(result and result.returncode == 0)


def git_distance(repo: str, holder: str, head: str, remote: str = "") -> int | None:
    """Commits between holder and head (either direction), or None when unknown.

    A holder newer than head (a later landing compiled there first) is not in head's history, so
    it is fetched too."""
    if not (repo and SHA.match(holder) and SHA.match(head)):
        return None
    if holder == head:
        return 0
    if not has_commit(repo, holder):
        fetch_commits(repo, remote, holder)
    result = git(repo, "rev-list", "--count", f"{holder}...{head}")
    out = result.stdout.strip() if result and result.returncode == 0 else ""
    return int(out) if out.isdigit() else None


def choose(roots: Sequence[str], sides: Sequence[str], side_label: str,
           distance_of: Callable[[str], tuple[str, int | None]], busy_hosts: set[str] = frozenset()) -> dict[str, str] | None:
    """The owned placement for this read, or None when no owned runner is free."""
    root_label = side_label.replace("glaeda-side-", "glaeda-root-", 1)
    eligible = [name for name in roots if host_of(name) not in busy_hosts]
    unique_hosts = list(dict.fromkeys(host_of(name) for name in eligible))
    if len(unique_hosts) > 1:
        with ThreadPoolExecutor(max_workers=min(6, len(unique_hosts))) as pool:
            dist_by_host = dict(zip(unique_hosts, pool.map(distance_of, unique_hosts)))
    else:
        dist_by_host = {h: distance_of(h) for h in unique_hosts}
    scored = []
    for name in eligible:
        holder, distance = dist_by_host[host_of(name)]
        if distance is not None:
            scored.append((distance, host_of(name), name, holder))
    if scored:
        distance, host, name, holder = min(scored)
        return {"runs_on": json.dumps([root_label, static_label(name)]), "runner_label": root_label,
                "pool": "owned", "host": host, "holder_sha": holder, "gap": str(distance),
                "reason": f"{name} is free on {host}, whose cache is {distance} commits from this landing"}
    if sides:
        return {"runs_on": json.dumps(side_label), "runner_label": side_label, "pool": "owned", "host": "",
                "holder_sha": "", "gap": "", "reason": f"no free host holds a near cache; {len(sides)} side runners are free"}
    if roots:
        name = roots[0]
        return {"runs_on": json.dumps([root_label, static_label(name)]), "runner_label": root_label,
                "pool": "owned", "host": host_of(name), "holder_sha": "", "gap": "",
                "reason": f"no free host holds a near cache; {name} is free (cold for this tree)"}
    return None


def place(env: Mapping[str, str], read_runners: Callable[[], Sequence[Mapping[str, Any]]],
          read_holders: Callable[[str], Sequence[Mapping[str, Any]]],
          read_in_flight: Callable[[], tuple[set[str], set[str]]] = lambda: (set(), set()),
          sleep: Callable[[float], None] = time.sleep, clock: Callable[[], float] = time.monotonic,
          overflow: Callable[[], tuple[str, str, bool]] | None = None,
          room: Callable[[str, Sequence[Mapping[str, Any]]], tuple[str, str]] | None = None) -> dict[str, str]:
    side_label = env.get("SIDE_LABEL", "")
    def skipped(reason: str) -> dict[str, str]:
        return {"runs_on": "", "runner_label": "", "pool": "none", "host": "", "holder_sha": "", "gap": "",
                "reason": reason + "; no landing compile (the DEV run compiles this commit)"}

    fresh_label = (env.get("FRESH_LABEL") or "").strip()
    if not side_label.startswith("glaeda-side-"):
        if fresh_label:  # a DEV daily keeps the route its run already has
            return {**DAILY_KEEP, "reason": f"owned pools are off for this run (side route {side_label or 'unset'})"}
        return skipped(f"owned pools are off for this run (side route {side_label or 'unset'})")
    head, repo_id = env.get("SHA", ""), env.get("GITHUB_REPOSITORY_ID", "")
    gap_repo, gap_remote = env.get("GAP_REPO", ""), env.get("GAP_REMOTE", "")
    wait, poll = float(env.get("WAIT_SECONDS") or 120), max(1.0, float(env.get("POLL_SECONDS") or 30))
    holders: dict[str, tuple[str, int | None]] = {}
    holders_lock = threading.Lock()

    def distance_of(host: str) -> tuple[str, int | None]:
        with holders_lock:
            if host in holders:
                return holders[host]
        try:
            sha = holder_sha(read_holders(host), host, repo_id)
        except Exception as error:  # noqa: BLE001 - an unreadable record is a cold host
            print(f"dev_landing_place: holder record of {host} unreadable: {error}", file=sys.stderr)
            sha = ""
        val = (sha, git_distance(gap_repo, sha, head, gap_remote) if sha else None)
        with holders_lock:
            holders.setdefault(host, val)
            return holders[host]

    if fresh_label:
        return place_daily(side_label, fresh_label, read_runners, distance_of, overflow,
                           nightly_label=(env.get("NIGHTLY_LABEL") or "").strip(), room=room)
    try:
        taken, busy_hosts = read_in_flight()
    except Exception as error:  # noqa: BLE001 - unknown in-flight landings: place on the live state
        print(f"dev_landing_place: landings in flight unreadable: {error}", file=sys.stderr)
        taken, busy_hosts = set(), set()
    started = clock()
    reads = 0
    while True:
        reads += 1
        try:
            roots, sides = free_runners(read_runners(), side_label, taken)
        except Exception as error:  # noqa: BLE001 - nobody saw an owned runner free
            return skipped(f"owned runners unreadable ({error})")
        picked = choose(roots, sides, side_label, distance_of, busy_hosts)
        if picked:
            return picked
        if clock() - started + poll > wait:
            return skipped(f"no owned runner was free in {reads} looks over {int(clock() - started)}s")
        sleep(poll)


def place_daily(side_label: str, fresh_label: str, read_runners: Callable[[], Sequence[Mapping[str, Any]]],
                distance_of: Callable[[str], tuple[str, int | None]],
                overflow: Callable[[], tuple[str, str, bool]] | None = None, nightly_label: str = "",
                room: Callable[[str, Sequence[Mapping[str, Any]]], tuple[str, str]] | None = None) -> dict[str, str]:
    """A DEV daily's compile: the idle runner nearest its cache, from one runner listing (see the module doc).

    The order: an idle owned runner on the nearest cache, then an idle nightly slot (NIGHTLY_LABEL; the runner hook
    ranks the DEV daily compile nightly-tier, so the slot admits it), then an idle DEV slot, then a moving
    owned class pool with room (`room`, owned_room()), then a moving Blacksmith overflow, then a busy DEV slot.
    Never the shared side label."""
    root_label = side_label.replace("glaeda-side-", "glaeda-root-", 1)
    try:
        runners = list(read_runners())
    except Exception as error:  # noqa: BLE001 - nobody saw an owned runner idle: keep the route
        return {**DAILY_KEEP, "reason": f"owned runners unreadable ({error}); the compile keeps its route"}
    online = [runner for runner in runners if runner.get("name") and runner.get("status") == "online"]
    occupied = {host_of(str(runner["name"])) for runner in online if runner.get("busy")}
    idle = [(str(runner["name"]), {str(label.get("name")) for label in runner.get("labels") or []
                                   if isinstance(label, Mapping)}) for runner in online if not runner.get("busy")]
    slots = [(name, labels) for name, labels in idle if fresh_label in labels]
    scored = []
    for name, labels in idle:
        if host_of(name) in occupied:
            continue
        pinned = static_label(name) in labels
        if fresh_label in labels and (pinned or len(slots) == 1):
            kind, label, runs_on = 0, fresh_label, [fresh_label, static_label(name)] if pinned else fresh_label
        elif root_label in labels and pinned:
            kind, label, runs_on = 1, root_label, [root_label, static_label(name)]
        else:
            continue
        holder, distance = distance_of(host_of(name))
        if distance is not None:
            scored.append(((distance, kind, name), holder, label, runs_on))
    if scored:
        (distance, _, name), holder, label, runs_on = min(scored, key=lambda item: item[0])
        return {"runs_on": json.dumps(runs_on), "runner_label": label, "pool": "owned", "host": host_of(name),
                "holder_sha": holder, "gap": str(distance),
                "reason": f"{name} is idle on {host_of(name)}, whose cache is {distance} commits from this commit"}
    if nightly_label:
        # Leo's rule: "Nightlies come first on the fleet". The nightly slots take only feed work, so an idle one is a
        # place at the front; the pick is the nightly build's own (nightly_build_runner.owned_route()).
        import nightly_build_runner as nightly  # noqa: PLC0415 - the checked-out base's picker

        label, why = nightly.owned_route(nightly_label, online)
        if label:
            return {**DAILY_KEEP, "runs_on": json.dumps(label), "runner_label": label, "pool": "owned",
                    "reason": f"no idle runner on a free host with a cache record; nightly slot: {why}"}
    if slots:
        return {**DAILY_KEEP, "runs_on": json.dumps(fresh_label), "runner_label": fresh_label, "pool": "owned",
                "reason": f"no idle runner on a free host with a cache record; {len(slots)} DEV slots are idle"}
    # Never the shared side label, even with a side runner idle in this one listing: GitHub hands that label's queue
    # out oldest first, so the compile joins the tail behind every PR job queued there (run 44941204257, 2026-11-21:
    # queued 76 min on glaeda-side-std-xcode-26.6 behind about 130 jobs, then refused for capacity). Leo's rule:
    # "Nightlies come first on the fleet".
    # An owned class pool with more idle runners than its family has jobs queued starts the compile now, before any
    # Blacksmith label (CI routing is minis first; Blacksmith takes overflow only).
    if room is not None:
        class_label = side_label.replace("glaeda-side-", "glaeda-", 1)
        label, why = room(class_label, online)
        if label:
            return {**DAILY_KEEP, "runs_on": json.dumps(label), "runner_label": label, "pool": "owned",
                    "reason": f"no idle runner on a free host with a cache record and no idle DEV slot; owned pool "
                              f"with room: {why}"}
    label, why, stalled_everywhere = overflow() if overflow is not None else ("", "no Blacksmith pick", True)
    if label and not stalled_everywhere:
        return {**DAILY_KEEP, "runs_on": json.dumps(label), "runner_label": label, "pool": "blacksmith",
                "reason": f"no owned runner is idle; Blacksmith macOS overflow: {why}"}
    if any(fresh_label in {str(label.get("name")) for label in runner.get("labels") or [] if isinstance(label, Mapping)}
           for runner in online):
        return {**DAILY_KEEP, "runs_on": json.dumps(fresh_label), "runner_label": fresh_label, "pool": "owned",
                "reason": f"no owned runner is idle and Blacksmith macOS gives no moving label ({why}); the compile "
                          "waits on a busy DEV slot, behind feed work only"}
    return {**DAILY_KEEP, "reason": "no owned runner is idle and no DEV slot is online; the compile keeps its route"}


def blacksmith_overflow(variable: str, snapshot: Mapping[str, Any] | None, now: dt.datetime) -> tuple[str, str, bool]:
    """(the Blacksmith macOS 26 label whose queue moves, why, whether a fresh snapshot sees every one stalled).

    The nightly signer's pick (nightly_sign_runner.pick()), which nightly-next's app build overflows to as well:
    the variable's label, then 6 vCPU, then 12 vCPU, past any a fresh snapshot saw stalled or shows dead. With no
    fresh snapshot the pick is unverified (its default size) and nothing counts as stalled everywhere, as for
    the nightly (nightly_build_runner.blacksmith_stalled_everywhere())."""
    import nightly_sign_runner as picker  # noqa: PLC0415 - the checked-out base's picker

    labels = picker.candidates(variable)
    stuck = picker.stalled(snapshot, labels, now)
    label, why = picker.pick(variable, snapshot, now)
    # A label queued at its slot count or more is no overflow (cascade.queued_full()): the compile takes another
    # size that is neither full nor stalled, else waits on the owned DEV slot.
    full = picker.cascade.queued_full(snapshot, now)
    if label in full:
        other = next((candidate for candidate in labels
                      if candidate not in full and candidate not in (stuck or ())), "")
        if not other:
            return "", f"every Blacksmith macOS label is queued at its slot count ({', '.join(sorted(full))})", True
        label, why = other, f"`{other}`, past `{label}` queued at its slot count"
    # 12 vCPU starts a job only while nothing queues on any Blacksmith macOS label (next_macos_cascade's pool
    # rule, pool_queued()): the labels share one organization pool and the 6 vCPU jobs take each freed slot first.
    # 2026-11-27: five DEV daily compiles placed here from 19:29Z, past 6 vCPU queued at its slot count, still
    # queued at 22:53Z (202 min) with 12 vCPU running 0 while 6 vCPU ran 17 (hosted#1014).
    waiting = large_blocked(snapshot, now)
    if label == picker.cascade.LARGE and waiting:
        other = next((candidate for candidate in labels if candidate != label
                      and candidate not in full and candidate not in (stuck or ())), "")
        if not other:
            return "", (f"`{label}` starts nothing while {waiting} Blacksmith macOS job(s) queue in its shared pool, "
                        "and no other size moves"), True
        label, why = other, f"`{other}`, past `{label}` ({waiting} job(s) queued in its shared pool)"
    return label, why, bool(stuck) and all(candidate in stuck for candidate in labels)


def large_blocked(snapshot: Mapping[str, Any] | None, now: dt.datetime) -> int:
    """The jobs a snapshot at most RESERVED_SNAPSHOT_MINUTES old (the slot count's bound) shows queued on every
    Blacksmith macOS label, 0 without one: while any queue, a 12 vCPU job waits for twelve vCPUs freed at once."""
    import next_macos_cascade as cascade  # noqa: PLC0415 - the checked-out base's pool rule

    if not isinstance(snapshot, Mapping) or not isinstance(snapshot.get("pools"), Mapping):
        return 0
    try:
        generated = dt.datetime.fromisoformat(str(snapshot.get("generated_at") or "").replace("Z", "+00:00"))
    except ValueError:
        return 0
    if generated.tzinfo is None or not -5 <= (now - generated).total_seconds() / 60 <= cascade.RESERVED_SNAPSHOT_MINUTES:
        return 0
    pools = snapshot["pools"]
    return cascade.pool_queued({label: cascade._field(pools, label, "queued")  # noqa: SLF001 - its own reader
                                for label in pools if cascade.pool_label(str(label))})


def owned_room(class_label: str, online: Sequence[Mapping[str, Any]], snapshot: Mapping[str, Any] | None,
               now: dt.datetime) -> tuple[str, str]:
    """(class_label, why) when it has more idle online runners than its family has jobs queued, by a snapshot under
    ROOM_SNAPSHOT_MINUTES old; ("", why) otherwise. With no fresh snapshot the family's queue is unknown, so no room
    is claimed and the placement goes on as before (the queue janitor's sweep is the only queue source)."""
    import simple_pool_picker as picker  # noqa: PLC0415 - the checked-out base's family rule

    family = picker.owned_family(class_label)
    if not family or not picker.OWNED.fullmatch(class_label):
        return "", f"`{class_label}` is no owned class pool"
    try:
        generated = dt.datetime.fromisoformat(str((snapshot or {}).get("generated_at") or "").replace("Z", "+00:00"))
    except ValueError:
        generated = None
    if generated is None or generated.tzinfo is None:
        return "", "no pool snapshot to count the owned queue"
    age = (now - generated).total_seconds() / 60
    if age > ROOM_SNAPSHOT_MINUTES:
        return "", f"the pool snapshot is {age:.0f} min old (over {ROOM_SNAPSHOT_MINUTES}) to count the owned queue"
    pools = (snapshot or {}).get("pools") or {}
    queued = 0
    for name, entry in (pools.items() if isinstance(pools, Mapping) else ()):
        if isinstance(entry, Mapping) and picker.owned_family(str(name)) == family:
            try:
                queued += max(0, int(entry.get("queued") or 0))
            except (TypeError, ValueError):
                continue
    idle = sum(1 for runner in online if not runner.get("busy") and any(
        isinstance(item, Mapping) and item.get("name") == class_label for item in runner.get("labels") or []))
    if idle > queued:
        return class_label, (f"`{class_label}` has {idle} idle runners and its family {queued} jobs queued "
                             f"(snapshot {age:.0f} min old)")
    return "", f"`{class_label}` has {idle} idle runners for {queued} jobs queued on its family"


def gap_main(source: str, head: str) -> int:
    if not (SHA.match(source) and SHA.match(head)):
        return 0
    if source == head:
        print(0)
        return 0
    remote = os.environ.get("GAP_REMOTE") or (
        f"{os.environ.get('GITHUB_SERVER_URL', 'https://github.com')}/{os.environ.get('GITHUB_REPOSITORY', 'manaflow-ai/cmux')}")
    with tempfile.TemporaryDirectory(prefix="cmux-dev-gap-") as repo:
        git(repo, "init", "-q", "--bare")
        fetch_commits(repo, remote, head)
        distance = git_distance(repo, source, head, remote)
        if distance is not None:
            print(distance)
    return 0


def main(argv: Sequence[str]) -> int:
    if argv[:1] == ["gap"]:
        return gap_main(argv[1] if len(argv) > 1 else "", argv[2] if len(argv) > 2 else "")
    env = dict(os.environ)
    from pr_runner_pool import GitHub  # noqa: PLC0415 - the checked-out base's client

    token, repo = env.get("ROUTE_TOKEN", ""), env.get("GITHUB_REPOSITORY", "")
    api = GitHub(token, repo) if token and repo else None
    first_look = True

    def read_runners() -> Sequence[Mapping[str, Any]]:
        nonlocal first_look
        use_state, first_look = first_look, False
        if api is None:
            raise RuntimeError("no routing token")
        return api.runners(use_state=use_state)

    def read_holders(host: str) -> Sequence[Mapping[str, Any]]:
        if api is None:
            return []
        return api.get(f"/actions/artifacts?name={HOLDER_PREFIX}{host}&per_page=10").get("artifacts") or []

    def read_in_flight() -> tuple[set[str], set[str]]:
        if api is None:
            return set(), set()
        runs = []
        # The landing compile runs in cmux-next-dev-landing.yml (split out of cmux-next.yml for its size); runs
        # of cmux-next.yml from before the split still count while they are in flight.
        for workflow in LANDING_WORKFLOWS:
            runs += api.get(f"/actions/workflows/{workflow}/runs?event=push&branch={BRANCH}&status=in_progress"
                            "&per_page=30").get("workflow_runs") or []
        runs.sort(key=lambda run: str(run.get("created_at") or ""), reverse=True)
        return in_flight(runs, lambda run_id: api.get(f"/actions/runs/{run_id}/jobs?filter=latest&per_page=100")
                         .get("jobs") or [], env.get("GITHUB_RUN_ID", ""), dt.datetime.now(dt.timezone.utc))

    snapshots: list[Mapping[str, Any] | None] = []

    def snapshot_now(now: dt.datetime) -> Mapping[str, Any] | None:
        # One read for the owned room and the Blacksmith overflow both.
        if not snapshots:
            snapshot = None
            if api is not None:
                try:
                    snapshot = api.snapshot(now=now)
                except Exception as error:  # noqa: BLE001 - an unread snapshot is an unverified pick
                    print(f"dev_landing_place: pool snapshot unreadable: {error}", file=sys.stderr)
            snapshots.append(snapshot)
        return snapshots[0]

    def overflow() -> tuple[str, str, bool]:
        now = dt.datetime.now(dt.timezone.utc)
        return blacksmith_overflow(env.get("BLACKSMITH_CANDIDATE", ""), snapshot_now(now), now)

    def room(class_label: str, online: Sequence[Mapping[str, Any]]) -> tuple[str, str]:
        now = dt.datetime.now(dt.timezone.utc)
        return owned_room(class_label, online, snapshot_now(now), now)

    outputs = place(env, read_runners, read_holders, read_in_flight, overflow=overflow,
                    room=None if (env.get("CI_DEV_COMPILE_OWNED_ROOM") or "").strip() == "0" else room)
    print(f"::notice title=DEV landing placement::{outputs['reason']}", file=sys.stderr)
    for key in ("runs_on", "runner_label", "pool", "host", "holder_sha", "gap", "reason"):
        print(f"{key}={' '.join(str(outputs.get(key, '')).split())}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
